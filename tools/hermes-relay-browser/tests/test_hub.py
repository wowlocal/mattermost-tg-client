"""Tests of the Hub tools (docs/relay-nav-activity-hub.md §5.2, §5.6): relay_hub_post / update / remove / list against
a fake plugin, the templates (stat, progress, list) and their field caps, the errors (removed_by_person, muted,
hub_full, the rate limit, an old plugin), relay_widget_snapshot(hub=…) on the phone and the Mac, the guidance, and the
smoke bot CLI (tools/relay-hub-bot.py).

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest discover -s tests -v
A real Mac render of the templates runs when playwright-core is there (mac-render/node_modules, or
RELAY_SNAPSHOT_PLAYWRIGHT pointing at a mac-render folder that has it); RELAY_SNAPSHOT_SKIP_RENDER=1 skips it.
"""

from __future__ import annotations

import base64
import copy
import importlib.util
import io
import json
import os
import re
import sys
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import relay_browser  # noqa: E402
from relay_browser import agent_bridge, apps, hub, snapshots  # noqa: E402

USER, CHANNEL, BOT = "u" * 26, "c" * 26, "b" * 26
PNG = base64.b64encode(b"\x89PNG fake").decode()


class FakePlugin:
    """/v1/hub as plugin 0.13.0 answers it, in memory; legacy: an older plugin (404 unknown route)."""

    def __init__(self, legacy=False):
        self.legacy = legacy
        self.widgets: dict[str, dict] = {}
        self.removed: dict[str, int] = {}
        self.muted = False
        self.calls: list[tuple[str, str, dict | None]] = []
        self.rate_limit_next = 0  # answer the next N data writes 429
        self.stale_next = 0
        self.full = False
        # Live cards (plugin 0.16.6): the feature, and the bot's apps with their widgets (None: no version yet).
        self.live = True
        self.apps: dict[str, list | None] = {"zont": ["pressure", "log"], "fresh": None}

    def live_refusal(self, live):
        """The plugin's checks of a live source: (status, body) or None."""
        if live is None:
            return None
        if live["app"] not in self.apps:
            return 400, {"ok": False, "error": "unknown_app", "detail": f"live.app {live['app']} is not one of your apps for this person"}
        widgets = self.apps[live["app"]]
        if widgets is not None and live["widget"] not in widgets:
            return 400, {"ok": False, "error": "unknown_widget", "widgets": widgets,
                         "detail": f"the app {live['app']} (v1) has no widget {live['widget']} in its relay.json"}
        return None

    def live_warning(self, live):
        if live and self.apps.get(live["app"], []) is None:
            return f"the app {live['app']} has no version yet"
        return None

    def __call__(self, method, url, token, body=None, timeout_s=60):
        self.calls.append((method, url, copy.deepcopy(body)))
        if self.legacy:
            return 404, {"ok": False, "error": "not_found", "detail": "unknown route"}
        path = url.split("/plugins/org.relaychat.browser", 1)[-1]
        if method == "GET" and path.startswith("/v1/hub?user_id="):
            return 200, {"widgets": [dict(w) for w in self.widgets.values()], "muted": self.muted,
                         "removed": sorted(self.removed), "removed_until": dict(self.removed), "rev": 3,
                         "limits": {"per_bot": 6, "per_person": 24, "used_by_you": len(self.widgets), "used": len(self.widgets)}}
        if method == "POST" and path == "/v1/hub/widgets":
            slug = body["slug"]
            if slug in self.removed and not body.get("after_removal"):
                return 409, {"ok": False, "error": "removed_by_person", "removed_until": self.removed[slug], "detail": "x"}
            if self.full and slug not in self.widgets:
                return 409, {"ok": False, "error": "hub_full", "detail": "you already have 6 widgets", "slugs": sorted(self.widgets)}
            if self.rate_limit_next:
                self.rate_limit_next -= 1
                return 429, {"ok": False, "error": "rate_limited", "retry_after": 0.01}
            refusal = self.live_refusal(body.get("live"))
            if refusal:
                return refusal
            old = self.widgets.get(slug)
            w = {"id": BOT + "." + slug, "bot": BOT, "slug": slug, "title": body["title"], "size": body.get("size", "s"),
                 "sizes": body.get("sizes") or [body.get("size", "s")], "template": body.get("template"),
                 "fields": body.get("fields"), "data": body.get("data", body.get("fields")),
                 "data_rev": (old or {}).get("data_rev", 0) + 1, "html_rev": (old or {}).get("html_rev", 0) + (0 if old and old.get("_html") == body["html"] else 1),
                 "_html": body["html"]}
            if body.get("live"):
                w["live"] = dict({"every": 900}, **body["live"])  # a re-post has no checked_at
            if body.get("relevance"):
                w["relevance"] = body["relevance"]
            self.widgets[slug] = w
            out = {"ok": True, "widget": w, "created": old is None, "visible": not self.muted, "muted": self.muted}
            if self.live_warning(body.get("live")):
                out["warning"] = self.live_warning(body.get("live"))
            return 200, out
        if method == "PATCH" and path.startswith("/v1/hub/widgets/"):
            slug = path.rsplit("/", 1)[1]
            w = self.widgets.get(slug)
            if w is None:
                return 404, {"ok": False, "error": "hub_widget_not_found", "detail": "no such"}
            if self.rate_limit_next and ("fields" in body or "data" in body):
                self.rate_limit_next -= 1
                return 429, {"ok": False, "error": "rate_limited", "retry_after": 0.01, "retry_after_ms": 10}
            if self.stale_next:
                self.stale_next -= 1
                w["data_rev"] += 1
                w["fields"] = dict(w.get("fields") or {}, caption="someone else")
                return 409, {"ok": False, "error": "stale", "data_rev": w["data_rev"]}
            if body.get("if_data_rev") is not None and body["if_data_rev"] != w["data_rev"]:
                return 409, {"ok": False, "error": "stale", "data_rev": w["data_rev"]}
            refusal = self.live_refusal(body.get("live"))
            if refusal:
                return refusal
            for key in ("title", "size", "sizes", "link", "stale_after", "template", "relevance"):
                if key in body:
                    w[key] = body[key] or None
            if "live" in body:
                if body["live"]:
                    w["live"] = dict({"every": 900}, **body["live"])
                else:
                    w.pop("live", None)
                w.pop("checked_at", None)
            if not w.get("template"):
                w.pop("live", None)
            if "html" in body:
                w["_html"] = body["html"]
                w["html_rev"] += 1
            if "fields" in body:
                w["fields"] = body["fields"]
                w["data"] = body["fields"]
                w["data_rev"] += 1
            if "data" in body:
                w["data"] = body["data"]
                w["data_rev"] += 1
            return 200, {"ok": True, "widget": w, "visible": not self.muted, "muted": self.muted}
        if method == "DELETE" and path.startswith("/v1/hub/widgets/"):
            slug = path.split("/v1/hub/widgets/", 1)[1].split("?", 1)[0]
            return 200, {"ok": True, "removed": self.widgets.pop(slug, None) is not None}
        if method == "GET" and path.startswith("/v1/relevance?user_id="):
            return 200, {"targets": [], "devices": [{"device": "ios-1", "name": "iPhone", "form": "phone", "platform": "ios",
                                                     "tz": "Europe/Minsk", "reported_at": 1}]}
        if method == "GET" and path == "/v2/config":
            return 200, {"features": ["widget_snapshot", "chat_widget_snapshot", "app_snapshot", "hub", "hub_snapshot"]
                         + (["hub_visual", "hub_live"] if self.live else ["hub_visual"])}
        return 404, {"ok": False, "error": "not_found", "detail": "unknown route"}


class Base(unittest.TestCase):
    def setUp(self):
        self.plugin = FakePlugin()
        patches = [mock.patch.object(hub, "_target", return_value=(USER, CHANNEL, None)),
                   mock.patch.object(hub, "_credentials", return_value=("http://mm", "tok")),
                   mock.patch.object(hub, "_request", side_effect=lambda *a, **k: self.plugin(*a, **k)),
                   mock.patch.object(hub.time, "sleep", lambda s: None),
                   mock.patch.object(hub, "fetch_html", side_effect=self.stored_html)]
        hub._HTML_CURRENT.clear()
        hub._FEATURES.clear()
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    html_fetches = 0

    def stored_html(self, base, token, bot, slug, user):
        self.html_fetches += 1
        w = self.plugin.widgets.get(slug)
        return (w["_html"], None) if w else (None, "HTTP 404")

    def call(self, fn, args=None):
        return json.loads(fn(args or {}))

    def sent(self, method):
        return [c for c in self.plugin.calls if c[0] == method]


# MARK: templates


class TemplateTests(unittest.TestCase):
    def test_each_template_reads_public_data_and_is_small(self):
        for template in hub.TEMPLATES:
            html = hub.render_template(template)
            self.assertIn("TelegramWidget", html)
            self.assertIn("publicData", html)
            self.assertIn("publicDataChanged", html)
            self.assertIn("TW.ready", html)
            # Profile 1: no network, no external anything, no vh, no :has(), no inputs.
            self.assertNotRegex(html, r"https?://|fetch\(|XMLHttpRequest|@font-face|\bvh\b|:has\(|<input|<form|url\(")
            self.assertLess(len(zlib.compress(html.encode(), 9)), 4096, template)
            # Light and dark: the runtime's theme vars and its colour scheme.
            self.assertIn("--tg-theme-text-color", html)
            self.assertIn("--tg-theme-hint-color", html)
            self.assertIn("colorScheme", html)
            self.assertIn("prefers-color-scheme:dark", html)
            # The two tile widths.
            # The two tile widths: small below 300 px (171 on a phone, 290 on an iPad), wide above.
            self.assertIn("innerWidth||171)<300", html)
            # Telegram's native runtime (litehtml), as measured with hub_snapshot on the device: a fixed 96 px box
            # with every line absolutely placed; height: 100% + border-box clipped the captions, floats draw over an
            # ellipsis, script-set table widths are not applied, scrollWidth is not the text's width.
            self.assertIn(".w{position:relative;height:96px;overflow:hidden", html)
            for banned in ("height:100%", "box-sizing", "float:", "<table", "display:flex", "scrollWidth", " gap:"):
                self.assertNotIn(banned, html, (template, banned))
            # The bot's avatar sits over the bottom-trailing corner (iOS: 18 pt, 8 pt from the edges): the caption and
            # the rows that reach the bottom 30 px end 30 px from the right.
            if template in ("stat", "progress"):
                self.assertIn(".c{font-size:12px;color:var(--h);right:30px}", html)
            # Every visible line ends in an ellipsis instead of wrapping.
            self.assertIn("white-space:nowrap;overflow:hidden;text-overflow:ellipsis", html)
            # Values only as text (never innerHTML).
            self.assertNotIn("innerHTML", html)
        # The same html for every widget of a template: an update needs no new html.
        self.assertEqual(hub.render_template("stat"), hub.render_template("stat"))
        with self.assertRaises(ValueError):
            hub.render_template("chart")

    def test_the_avatar_corner_is_kept_clear(self):
        self.assertEqual((hub.BADGE_INSET, hub.BADGE_TOP), (30, 70))
        list_html = hub.render_template("list")
        # Every row's value ends 30 px in (one straight column); rows 3 and 4 reach the avatar's rows, 1 and 2 do not.
        self.assertIn("pair('a'+n,'b'+n,r.value,12,.45,30)", list_html)
        self.assertEqual([t + 16 > hub.BADGE_TOP for t in hub._ROW_TOPS], [False, False, True, True])
        self.assertIn("bottom-right corner clear", hub.SCHEMAS["relay_hub_post"]["description"])
        ref = (ROOT / "skills" / "relay" / "references" / "hub.md").read_text()
        self.assertIn("Keep the bottom-right corner clear", ref)

    def test_stat_fields(self):
        f, problem = hub.normalize_fields("stat", '{"value": "42", "spark": "1, 2, 3.5", "trend": "UP", "tone": "OK"}', "CI")
        self.assertIsNone(problem)
        self.assertEqual(f, {"value": "42", "spark": [1, 2, 3.5], "trend": "up", "tone": "ok", "title": "CI"})
        self.assertIn("value", hub.normalize_fields("stat", {"title": "x"})[1])
        self.assertIn("at most 12", hub.normalize_fields("stat", {"value": 1, "spark": list(range(13))})[1])
        self.assertIn("numbers", hub.normalize_fields("stat", {"value": 1, "spark": [1, "x"]})[1])
        self.assertIn("trend", hub.normalize_fields("stat", {"value": 1, "trend": "sideways"})[1])
        self.assertIn("tone", hub.normalize_fields("stat", {"value": 1, "tone": "pink"})[1])

    def test_progress_fields(self):
        f, problem = hub.normalize_fields("progress", {"steps": "build > test > ship", "current": "1", "percent": "40%"})
        self.assertIsNone(problem)
        self.assertEqual((f["steps"], f["current"], f["percent"]), (["build", "test", "ship"], 1, 40))
        self.assertIn("at most 6", hub.normalize_fields("progress", {"steps": list("abcdefg")})[1])
        self.assertIn("current", hub.normalize_fields("progress", {"steps": ["a", "b"], "current": 2})[1])
        self.assertIn("0 to 100", hub.normalize_fields("progress", {"percent": 120})[1])

    def test_list_fields(self):
        f, problem = hub.normalize_fields("list", {"title": "Services", "rows": ["api: ok", ["db", "lag", "WARN"], {"label": "push", "state": "bad"}]})
        self.assertIsNone(problem)
        self.assertEqual(f["rows"], [{"label": "api", "value": "ok"}, {"label": "db", "value": "lag", "state": "warn"},
                                     {"label": "push", "state": "bad"}])
        f, _ = hub.normalize_fields("list", {"rows": {"api": "ok", "db": 3}})
        self.assertEqual(f["rows"], [{"label": "api", "value": "ok"}, {"label": "db", "value": 3}])
        self.assertIn("at most 4", hub.normalize_fields("list", {"rows": ["a", "b", "c", "d", "e"]})[1])
        self.assertIn("rows", hub.normalize_fields("list", {"title": "x"})[1])
        self.assertIn("state", hub.normalize_fields("list", {"rows": [{"label": "a", "state": "great"}]})[1])

    def test_fields_size_cap(self):
        problem = hub.normalize_fields("stat", {"value": 1, "caption": "é" * 600})[1]
        self.assertIn("1024", problem)

    def test_lenient_arguments(self):
        self.assertEqual(hub.parse_duration("90m", "x"), (5400, None))
        self.assertEqual(hub.parse_duration("2h", "x"), (7200, None))
        self.assertEqual(hub.parse_duration(" 1 day", "x"), (86400, None))
        self.assertEqual(hub.parse_duration(300, "x"), (300, None))
        self.assertIsNotNone(hub.parse_duration("soon", "x")[1])
        self.assertEqual(hub.parse_size("wide"), ("m", None))
        self.assertEqual(hub.parse_size("small"), ("s", None))
        self.assertIsNotNone(hub.parse_size("l2")[1])
        self.assertIsNotNone(hub.parse_size("l")[1])  # the Hub has no large tile
        self.assertEqual(hub.parse_sizes("s, m"), (["s", "m"], None))
        self.assertEqual(hub.parse_link("https://ci.example/run/7"), ({"url": "https://ci.example/run/7"}, None))
        self.assertEqual(hub.parse_link("chat"), ({"chat": True}, None))
        self.assertEqual(hub.parse_link("post:" + "p" * 26), ({"post": "p" * 26}, None))
        self.assertEqual(hub.parse_link("app:notes/#today"), ({"app": "notes", "path": "/#today"}, None))
        self.assertEqual(hub.parse_link('{"app": "notes"}'), ({"app": "notes"}, None))
        self.assertIsNotNone(hub.parse_link("somewhere")[1])
        self.assertEqual(hub.infer_template({"rows": []}), "list")
        self.assertEqual(hub.infer_template({"percent": 3}), "progress")
        self.assertEqual(hub.infer_template({"value": 3}), "stat")


# MARK: the tools


class PostTests(Base):
    def test_template_post(self):
        out = self.call(hub.relay_hub_post, {"slug": "Build", "title": "CI main", "template": "stat",
                                             "fields": '{"value": 42, "unit": "tests", "tone": "ok"}', "link": "https://ci.example/7",
                                             "expires_in": "6h", "stale_after": "15m"})
        self.assertTrue(out["ok"], out)
        self.assertEqual((out["slug"], out["created"], out["visible"], out["muted"]), ("build", True, True, False))
        self.assertIn("relay_widget_snapshot(hub=\"build\")", out["check"])
        _, url, body = self.sent("POST")[0]
        self.assertTrue(url.endswith("/plugins/org.relaychat.browser/v1/hub/widgets"))
        self.assertEqual((body["user_id"], body["channel_id"]), (USER, CHANNEL))
        self.assertEqual(body["template"], "stat")
        self.assertEqual(body["html"], hub.render_template("stat"))
        self.assertEqual(body["fields"], {"value": 42, "unit": "tests", "tone": "ok", "title": "CI main"})
        self.assertNotIn("data", body)  # the server mirrors fields into data
        self.assertEqual((body["size"], body["sizes"]), ("s", ["s", "m"]))
        self.assertEqual(body["link"], {"url": "https://ci.example/7"})
        self.assertEqual((body["expires_in"], body["stale_after"]), (21600, 900))
        # Posting the same slug replaces it.
        out = self.call(hub.relay_hub_post, {"slug": "build", "title": "CI main", "fields": {"value": 43}})
        self.assertEqual((out["created"], out["replaced"]), (False, True))
        self.assertEqual(self.sent("POST")[1][2]["template"], "stat")  # inferred from fields

    def test_list_defaults_to_wide_and_raw_html(self):
        self.call(hub.relay_hub_post, {"slug": "svc", "title": "Services", "template": "list", "fields": {"rows": ["api: ok"]}})
        self.assertEqual(self.sent("POST")[0][2]["size"], "m")
        out = self.call(hub.relay_hub_post, {"slug": "w", "title": "Weather", "html": "<b id=t></b>", "data": '{"t": 21}', "size": "wide"})
        self.assertTrue(out["ok"])
        body = self.sent("POST")[1][2]
        self.assertEqual((body["html"], body["data"], body["size"]), ("<b id=t></b>", {"t": 21}, "m"))
        self.assertNotIn("template", body)

    def test_bad_args(self):
        cases = [{"title": "x", "template": "stat", "fields": {"value": 1}},
                 {"slug": "x", "template": "stat", "fields": {"value": 1}},
                 {"slug": "x", "title": "x"},
                 {"slug": "x", "title": "x", "template": "stat"},
                 {"slug": "x", "title": "x", "template": "chart", "fields": {"value": 1}},
                 {"slug": "x", "title": "x", "template": "stat", "html": "<b>", "fields": {"value": 1}},
                 {"slug": "x", "title": "x", "fields": {"foo": 1}},
                 {"slug": "x", "title": "x", "template": "stat", "fields": {"value": 1, "spark": list(range(20))}},
                 {"slug": "x", "title": "x", "html": "<b>", "data": "x" * 1100},
                 {"slug": "x", "title": "x", "html": "a" * (33 * 1024)},
                 {"slug": "x", "title": "x", "template": "stat", "fields": {"value": 1}, "size": "huge"},
                 {"slug": "x", "title": "x", "template": "stat", "fields": {"value": 1}, "link": "nowhere"},
                 {"slug": "x", "title": "x", "template": "stat", "fields": {"value": 1}, "relevance": [1]},
                 {"slug": "x", "title": "x" * 61, "template": "stat", "fields": {"value": 1}},
                 {"slug": "x", "title": "x", "html": "<b>", "fields": {"value": 1}},
                 {"slug": "x", "title": "x", "template": "stat", "fields": {"value": 1}, "data": {"value": 1}},
                 {"slug": "x", "title": "x", "template": "stat", "fields": {"value": 1}, "size": "l"}]
        for args in cases:
            out = self.call(hub.relay_hub_post, args)
            self.assertEqual(out.get("error"), "bad_args", (args, out))
        self.assertEqual(self.sent("POST"), [])

    def test_removed_by_person_and_after_removal(self):
        self.plugin.removed["build"] = 1_900_000_000_000
        out = self.call(hub.relay_hub_post, {"slug": "build", "title": "CI", "fields": {"value": 1}})
        self.assertEqual(out["error"], "removed_by_person")
        self.assertIn("after_removal: true", out["detail"])
        self.assertIn("unless they ask", out["detail"])
        out = self.call(hub.relay_hub_post, {"slug": "build", "title": "CI", "fields": {"value": 1}, "after_removal": True})
        self.assertTrue(out["ok"])
        self.assertTrue(self.sent("POST")[-1][2]["after_removal"])

    def test_muted(self):
        self.plugin.muted = True
        out = self.call(hub.relay_hub_post, {"slug": "build", "title": "CI", "fields": {"value": 1}})
        self.assertTrue(out["ok"])
        self.assertEqual((out["visible"], out["muted"]), (False, True))
        self.assertIn("muted your Hub widgets", out["note"])

    def test_hub_full(self):
        self.plugin.widgets = {s: {"slug": s} for s in ("a", "b")}
        self.plugin.full = True
        out = self.call(hub.relay_hub_post, {"slug": "c", "title": "C", "fields": {"value": 1}})
        self.assertEqual(out["error"], "hub_full")
        self.assertEqual(out["your_slugs"], ["a", "b"])
        self.assertIn("relay_hub_update", out["detail"])

    def test_rate_limit_waits_once(self):
        self.plugin.rate_limit_next = 1
        self.assertTrue(self.call(hub.relay_hub_post, {"slug": "b", "title": "B", "fields": {"value": 1}})["ok"])
        self.assertEqual(len(self.sent("POST")), 2)
        self.plugin.rate_limit_next = 2
        out = self.call(hub.relay_hub_post, {"slug": "b", "title": "B", "fields": {"value": 2}})
        self.assertEqual(out["error"], "rate_limited")
        self.assertIn("2 s", out["detail"])

    def test_an_old_plugin(self):
        self.plugin.legacy = True
        for fn, args in ((hub.relay_hub_post, {"slug": "b", "title": "B", "fields": {"value": 1}}),
                         (hub.relay_hub_update, {"slug": "b", "fields": {"value": 2}}),
                         (hub.relay_hub_remove, {"slug": "b"}), (hub.relay_hub_list, {})):
            out = self.call(fn, args)
            self.assertEqual(out["error"], "not_supported", fn)
            self.assertIn("older than 0.13.0", out["detail"])

    def test_no_client(self):
        with mock.patch.object(hub, "_target", return_value=("", "", "no person here")):
            self.assertEqual(self.call(hub.relay_hub_post, {"slug": "b"})["error"], "no_client")


class UpdateTests(Base):
    def setUp(self):
        super().setUp()
        self.call(hub.relay_hub_post, {"slug": "deploy", "title": "Deploy", "template": "progress",
                                       "fields": {"steps": ["build", "test", "ship"], "current": 0, "eta": "9 min"}})
        self.plugin.calls.clear()

    def test_fields_are_merged(self):
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 1, "eta": None, "caption": "tests running"}})
        self.assertTrue(out["ok"], out)
        _, url, body = self.sent("PATCH")[0]
        self.assertTrue(url.endswith("/v1/hub/widgets/deploy"))
        self.assertEqual(body["fields"], {"steps": ["build", "test", "ship"], "current": 1, "title": "Deploy", "caption": "tests running"})
        self.assertNotIn("html", body)  # same template: no new html
        self.assertEqual(body["if_data_rev"], 1)
        self.assertEqual(out["fields"]["current"], 1)

    def test_caps_on_the_merged_fields(self):
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 5}})
        self.assertEqual(out["error"], "bad_args")
        self.assertEqual(self.sent("PATCH"), [])

    def test_template_change_sends_html(self):
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "template": "stat", "fields": {"value": "done", "tone": "ok"}})
        self.assertTrue(out["ok"], out)
        body = self.sent("PATCH")[0][2]
        self.assertEqual(body["template"], "stat")
        self.assertEqual(body["html"], hub.render_template("stat"))
        self.assertEqual(body["fields"], {"value": "done", "tone": "ok", "title": "Deploy"})
        self.assertEqual(self.call(hub.relay_hub_update, {"slug": "deploy", "template": "list"})["error"], "bad_args")

    def test_meta_only_needs_no_read(self):
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "expires_in": "1h", "size": "m"})
        self.assertTrue(out["ok"])
        self.assertEqual(len(self.plugin.calls), 1)
        self.assertEqual(self.plugin.calls[0][2], {"expires_in": 3600, "size": "m", "user_id": USER, "channel_id": CHANNEL})
        self.assertEqual(self.call(hub.relay_hub_update, {"slug": "deploy"})["error"], "bad_args")

    def test_title_changes_what_the_tile_shows(self):
        # M2: a template tile draws fields.title, so a new title is sent there too (merged into the current fields).
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "title": "Deploy relay"})
        self.assertTrue(out["ok"], out)
        _, url, read_body = self.plugin.calls[0]
        self.assertIn("channel_id=" + CHANNEL, url)  # the bot's read names the shared channel
        body = self.sent("PATCH")[0][2]
        self.assertEqual(body["title"], "Deploy relay")
        self.assertEqual(body["fields"], {"steps": ["build", "test", "ship"], "current": 0, "eta": "9 min", "title": "Deploy relay"})
        # An explicit fields.title wins.
        self.call(hub.relay_hub_update, {"slug": "deploy", "title": "Deploy", "fields": {"title": "Shipping"}})
        self.assertEqual(self.sent("PATCH")[-1][2]["fields"]["title"], "Shipping")
        # A raw-html widget's title is meta only.
        self.call(hub.relay_hub_post, {"slug": "w", "title": "Weather", "html": "<b>", "data": {"t": 1}})
        self.call(hub.relay_hub_update, {"slug": "w", "title": "Weather now"})
        self.assertNotIn("fields", self.sent("PATCH")[-1][2])

    def test_data_on_a_template_widget_becomes_fields(self):
        # S4: Android draws fields and iOS reads publicData (= fields): data alone would make them disagree.
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "data": '{"current": 2}'})
        self.assertTrue(out["ok"], out)
        body = self.sent("PATCH")[-1][2]
        self.assertNotIn("data", body)
        self.assertEqual(body["fields"]["current"], 2)
        self.assertEqual(self.call(hub.relay_hub_update, {"slug": "deploy", "data": "2"})["error"], "bad_args")
        self.assertEqual(self.call(hub.relay_hub_update, {"slug": "deploy", "data": {"a": 1}, "fields": {"b": 2}})["error"], "bad_args")

    def test_an_older_template_html_is_refreshed_on_the_next_update(self):
        # Posted before the avatar corner was kept clear: the next fields update carries the current html (a PATCH,
        # so link, expiry and relevance stay), and a tile already current is checked once per html_rev.
        self.plugin.widgets["deploy"]["_html"] = "<old progress html>"
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 1}})
        self.assertTrue(out["ok"], out)
        self.assertIn("html_refreshed", out)
        body = self.sent("PATCH")[-1][2]
        self.assertEqual(body["html"], hub.render_template("progress"))
        self.assertNotIn("template", body)
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 2}})
        self.assertNotIn("html", self.sent("PATCH")[-1][2])
        self.assertNotIn("html_refreshed", out)
        fetches = self.html_fetches
        self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 0}})
        self.assertEqual(self.sent("PATCH")[-1][2].get("html"), None)
        self.assertEqual(self.html_fetches, fetches)  # the html_rev was checked already: not fetched again

    def test_relevance_null_drops_it(self):
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "relevance": None})
        self.assertTrue(out["ok"], out)
        self.assertIn("relevance", self.sent("PATCH")[-1][2])
        self.assertIsNone(self.sent("PATCH")[-1][2]["relevance"])
        self.call(hub.relay_hub_update, {"slug": "deploy", "relevance": "null", "size": "m"})
        self.assertIsNone(self.sent("PATCH")[-1][2]["relevance"])

    def test_stale_is_merged_again(self):
        self.plugin.stale_next = 1
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 2}})
        self.assertTrue(out["ok"], out)
        last = self.sent("PATCH")[-1][2]
        self.assertEqual(last["fields"]["caption"], "someone else")  # the other write's change is kept
        self.assertEqual(last["fields"]["current"], 2)

    def test_rate_limit_waits_once(self):
        self.plugin.rate_limit_next = 1
        self.assertTrue(self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 1}})["ok"])
        self.assertEqual(len(self.sent("PATCH")), 2)

    def test_unknown_and_removed(self):
        out = self.call(hub.relay_hub_update, {"slug": "nope", "fields": {"value": 1}})
        self.assertEqual(out["error"], "hub_widget_not_found")
        self.assertIn("relay_hub_post", out["detail"])
        self.plugin.removed["gone"] = 1
        self.assertEqual(self.call(hub.relay_hub_update, {"slug": "gone", "fields": {"value": 1}})["error"], "removed_by_person")
        self.assertEqual(self.call(hub.relay_hub_update, {"slug": "nope", "title": "x"})["error"], "hub_widget_not_found")

    def test_raw_html_widget_takes_data(self):
        self.call(hub.relay_hub_post, {"slug": "w", "title": "Weather", "html": "<b>", "data": {"t": 1}})
        out = self.call(hub.relay_hub_update, {"slug": "w", "fields": {"t": 2}})
        self.assertEqual(out["error"], "bad_args")
        self.assertIn("send data", out["detail"])
        out = self.call(hub.relay_hub_update, {"slug": "w", "data": '{"t": 2}'})
        self.assertTrue(out["ok"])
        self.assertEqual(self.sent("PATCH")[-1][2]["data"], {"t": 2})

    def test_muted(self):
        self.plugin.muted = True
        out = self.call(hub.relay_hub_update, {"slug": "deploy", "fields": {"current": 1}})
        self.assertEqual((out["ok"], out["muted"], out["visible"]), (True, True, False))
        self.assertIn("muted", out["note"])


class RemoveListTests(Base):
    def test_remove_and_list(self):
        self.call(hub.relay_hub_post, {"slug": "build", "title": "CI", "fields": {"value": 1}})
        self.call(hub.relay_hub_post, {"slug": "w", "title": "Weather", "html": "<b>", "data": "21°"})
        self.plugin.removed["old"] = 5
        out = self.call(hub.relay_hub_list)
        self.assertTrue(out["ok"])
        self.assertEqual([w["slug"] for w in out["widgets"]], ["build", "w"])
        self.assertEqual(out["widgets"][0]["fields"], {"value": 1, "title": "CI"})
        self.assertEqual(out["widgets"][1]["data"], "21°")
        self.assertEqual(out["removed_by_person"], ["old"])
        self.assertFalse(out["muted"])
        self.assertEqual(out["limits"]["per_bot"], 6)
        out = self.call(hub.relay_hub_remove, {"slug": "build"})
        self.assertEqual((out["ok"], out["removed"]), (True, True))
        _, url, _ = self.sent("DELETE")[0]
        self.assertIn(f"/v1/hub/widgets/build?user_id={USER}&channel_id={CHANNEL}", url)
        out = self.call(hub.relay_hub_remove, {"slug": "build"})
        self.assertEqual(out["removed"], False)
        self.assertIn("not in the Hub", out["note"])
        self.plugin.muted = True
        self.assertIn("muted", self.call(hub.relay_hub_list)["note"])


# MARK: the picture


class HubSnapshotTests(unittest.TestCase):
    def setUp(self):
        snapshots._unavailable.clear()
        snapshots._server_features.clear()
        self.plugin = FakePlugin()
        self.plugin.widgets = {
            "build": {"slug": "build", "bot": BOT, "title": "CI", "size": "s", "template": "stat", "data": {"value": 42}},
            "svc": {"slug": "svc", "bot": BOT, "title": "Services", "size": "m", "data": "raw"}}
        self.command = mock.MagicMock(return_value={"ok": True, "rendered_on": "phone", "image_base64": PNG, "image_mime": "image/png",
                                                    "widgets": [{"id": "build", "size": "s", "theme": "light", "rendered": True, "errors": []}]})
        self.render = mock.MagicMock(return_value={"ok": True, "width": 100, "height": 50, "total_ms": 900, "image_base64": PNG,
                                                   "items": [{"id": "build", "size": "s", "theme": "light", "rendered": True, "errors": []}]})
        patches = [
            mock.patch.object(apps, "_base_and_target", return_value=(("http://mm", "tok", USER, CHANNEL), None)),
            mock.patch.object(snapshots, "_command_result", self.command),
            mock.patch.object(snapshots, "run_mac_render", self.render),
            mock.patch.object(snapshots, "_request", side_effect=lambda *a, **k: self.plugin(*a, **k)),
            mock.patch.object(snapshots, "_credentials", lambda: ("http://mm", "tok")),
            mock.patch.object(hub, "fetch_html", lambda base, token, bot, slug, user: (f"<p>{slug}</p>", None)),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def snap(self, args):
        out = snapshots.relay_widget_snapshot(args)
        return json.loads(out if isinstance(out, str) else out["text_summary"]), out

    def test_one_widget_on_the_phone(self):
        result, raw = self.snap({"hub": "build"})
        self.assertTrue(result["ok"])
        action, args = self.command.call_args[0][0], self.command.call_args[0][1]
        self.assertEqual((action, args), ("hub_snapshot", {"theme": "both", "slug": "build"}))
        reads = [c for c in self.plugin.calls if c[0] == "GET" and "/v1/hub?" in c[1]]
        self.assertIn(f"user_id={USER}&channel_id={CHANNEL}", reads[0][1])
        self.assertEqual(result["hub"], "build")
        self.assertIn("Do not open the Hub", result["guidance"])
        self.assertTrue(raw["_multimodal"])

    def test_all_widgets(self):
        self.snap({"hub": "all", "theme": "dark"})
        self.assertEqual(self.command.call_args[0][1], {"theme": "dark"})
        self.snap({"hub": True})
        self.assertEqual(self.command.call_args[0][1], {"theme": "both"})

    def test_mac_fallback_at_hub_tile_sizes(self):
        self.command.return_value = {"ok": False, "error": "client_unavailable"}
        result, _ = self.snap({"hub": "all", "theme": "light"})
        self.assertEqual((result["rendered_on"], result["approximate"]), ("mac", True))
        job = self.render.call_args[0][0]
        self.assertEqual(job["kind"], "hub")
        self.assertEqual(job["themes"], ["light"])
        by = {w["id"]: w for w in job["hub"]}
        self.assertEqual((by["build"]["width"], by["build"]["height"]), (171, 96))
        self.assertEqual((by["svc"]["width"], by["svc"]["height"]), (362, 96))
        self.assertEqual(by["build"]["public_data"], '{"value":42}')
        self.assertEqual(by["svc"]["public_data"], '"raw"')
        self.assertEqual(by["build"]["html"], "<p>build</p>")
        self.assertIn("raw-html", result["note"])

    def test_old_server_renders_on_the_mac(self):
        self.plugin.legacy = False
        original = self.plugin.__call__

        def old_config(method, url, token, body=None, timeout_s=60):
            if url.endswith("/v2/config"):
                return 200, {"features": ["widget_snapshot"]}
            return original(method, url, token, body, timeout_s)
        with mock.patch.object(snapshots, "_request", side_effect=old_config):
            result, _ = self.snap({"hub": "build"})
        self.command.assert_not_called()
        self.assertIn("older than 0.13.0", result["fallback_reason"])

    def test_errors(self):
        self.assertEqual(self.snap({"hub": "nope"})[0]["error"], "hub_widget_not_found")
        self.assertEqual(self.snap({"hub": "Bad Slug!"})[0]["error"], "bad_args")
        self.assertEqual(self.snap({"hub": "build", "app": "water"})[0]["error"], "bad_args")
        self.plugin.widgets = {}
        self.assertEqual(self.snap({"hub": "all"})[0]["error"], "no_hub_widgets")
        self.plugin.legacy = True
        self.assertEqual(self.snap({"hub": "all"})[0]["error"], "not_supported")

    def test_schema(self):
        props = snapshots.SCHEMAS["relay_widget_snapshot"]["parameters"]["properties"]
        self.assertIn("hub", props)
        self.assertIn("171×96", snapshots.SCHEMAS["relay_widget_snapshot"]["description"])


def _playwright_dir() -> str | None:
    if os.getenv("RELAY_SNAPSHOT_SKIP_RENDER") or not snapshots._node():
        return None
    explicit = os.getenv("RELAY_SNAPSHOT_PLAYWRIGHT")
    if explicit and (Path(explicit) / "node_modules" / "playwright-core").exists():
        return explicit
    local = ROOT / "mac-render"
    return str(local) if (local / "node_modules" / "playwright-core").exists() else None


@unittest.skipIf(_playwright_dir() is None, "node or playwright-core (mac-render/node_modules) missing")
class RealMacRenderTests(unittest.TestCase):
    def test_templates_render_at_both_sizes_without_overflow(self):
        items = []
        samples = {"stat": {"title": "CI main", "value": 42, "unit": "tests", "delta": "+3", "trend": "up", "tone": "ok", "spark": [1, 3, 2, 5], "caption": "2 min ago"},
                   "progress": {"title": "Deploy", "steps": ["build", "test", "sign", "upload"], "current": 2, "eta": "6 min", "caption": "signing"},
                   "list": {"title": "Services", "rows": [{"label": "api", "value": "ok", "state": "ok"}, {"label": "db", "value": "lag", "state": "warn"}, {"label": "push", "value": "down", "state": "bad"}, {"label": "livekit", "value": "ok"}]}}
        for template, fields in samples.items():
            for size in hub.SIZES:
                items.append({"id": f"{template}-{size}", "title": template, "size": size, "width": hub.TILE_POINTS[size][0],
                              "height": 96, "html": hub.render_template(template), "public_data": hub.compact(fields)})
        with mock.patch.dict(os.environ, {"RELAY_SNAPSHOT_PLAYWRIGHT": _playwright_dir()}):
            report = snapshots.run_mac_render({"kind": "hub", "themes": ["light", "dark"], "scale": 1, "hub": items})
        self.assertTrue(report.get("ok"), report)
        self.assertTrue(report.get("image_base64"))
        self.assertEqual(len(report["items"]), 12)
        for item in report["items"]:
            self.assertEqual(item["errors"], [], item)
            self.assertEqual(item["ready"], "signal", item)
            self.assertIsNone(item.get("overflow"), item)


# MARK: registration, guidance, the skill


class GuidanceTests(unittest.TestCase):
    def test_registered_in_relay_apps(self):
        class Ctx:
            def __init__(self):
                self.tools = []

            def register_tool(self, **kw):
                self.tools.append(kw)
        ctx = Ctx()
        hub.register(ctx)
        self.assertEqual([t["name"] for t in ctx.tools], ["relay_hub_post", "relay_hub_update", "relay_hub_remove", "relay_hub_list"])
        self.assertEqual({t["toolset"] for t in ctx.tools}, {"relay_apps"})
        self.assertIn("relay_apps", agent_bridge.NEVER_TOOLSETS)
        init = (Path(relay_browser.__file__)).read_text()
        self.assertIn("hub.register(ctx)", init)
        self.assertIn("hub_snapshot", relay_browser.SNAPSHOT_ACTIONS)

    def test_plugin_yaml(self):
        text = (Path(hub.__file__).parent / "plugin.yaml").read_text()
        self.assertIn("version: 0.36.1", text)
        for name in ("relay_hub_post", "relay_hub_update", "relay_hub_remove", "relay_hub_list"):
            self.assertIn(f"  - {name}\n", text)

    def test_visual(self):
        P = hub.parse_visual
        self.assertEqual(P({"icon": " 📦 "}), ({"icon": "📦"}, None))
        self.assertEqual(P("📦"), ({"icon": "📦"}, None))
        self.assertEqual(P("ring"), ({"chart": "ring"}, None))
        self.assertEqual(P('{"chart": "Spark"}'), ({"chart": "spark"}, None))
        self.assertIs(P(None)[0], None)
        self.assertIs(P("none")[0], hub.CLEAR)
        for bad in ({"icon": "OK"}, {"icon": "📦" * 9}, {"chart": "pie"}, {"icon": "📦", "chart": "ring"}, {"image": "x"}):
            self.assertIsNotNone(P(bad)[1], bad)
        post, problem = hub.build_post({"slug": "p", "title": "Parcel", "template": "progress", "fields": {"percent": 40},
                                        "visual": "ring"})
        self.assertIsNone(problem)
        self.assertEqual(post["visual"], {"chart": "ring"})
        post, problem = hub.build_post({"slug": "p", "title": "Parcel", "template": "list",
                                        "fields": {"rows": [{"label": "a"}]}, "visual": {"chart": "spark"}})
        self.assertIn("stat template", problem)
        post, problem = hub.build_post({"slug": "p", "title": "Parcel", "html": "<div></div>", "visual": "📦"})
        self.assertEqual(post["visual"], {"icon": "📦"})
        post, problem = hub.build_post({"slug": "p", "title": "P", "template": "stat", "fields": {"value": 1}, "visual": "none"})
        self.assertNotIn("visual", post)
        cur = {"template": "stat", "fields": {"title": "T", "value": 1, "spark": [1, 2]}, "visual": {"chart": "spark"}}
        upd, problem = hub.build_update({"slug": "t", "visual": None}, cur)
        self.assertIsNone(upd)  # absent: nothing to change
        upd, problem = hub.build_update({"slug": "t", "visual": "none"}, cur)
        self.assertEqual(upd, {"visual": None})
        upd, problem = hub.build_update({"slug": "t", "visual": {"icon": "📈"}}, cur)
        self.assertEqual(upd, {"visual": {"icon": "📈"}})
        # A new template that cannot draw the old chart drops it.
        upd, problem = hub.build_update({"slug": "t", "template": "progress", "fields": {"percent": 5}}, cur)
        self.assertIsNone(problem)
        self.assertIsNone(upd["visual"])
        upd, problem = hub.build_update({"slug": "t", "visual": "ring"}, dict(cur, fields={"value": 5, "unit": "%"}))
        self.assertEqual(upd["visual"], {"chart": "ring"})
        upd, problem = hub.build_update({"slug": "t", "visual": "bars"}, {"template": "progress", "fields": {"percent": 1}})
        self.assertIn("stat or list", problem)
        for name in ("relay_hub_post", "relay_hub_update"):
            self.assertIn("visual", hub.SCHEMAS[name]["parameters"]["properties"])
        self.assertEqual(P("ℹ️"), ({"icon": "ℹ️"}, None))
        self.assertEqual(P("1️⃣"), ({"icon": "1️⃣"}, None))
        self.assertIsNotNone(P({"icon": 5})[1])
        # Switching a template widget to raw html drops a chart it can no longer draw.
        upd, problem = hub.build_update({"slug": "t", "html": "<div></div>"}, cur)
        self.assertIsNone(problem)
        self.assertIsNone(upd["visual"])

    def test_update_with_only_a_chart_visual_reads_the_widget(self):
        # Review finding: relay_hub_update(visual="ring") alone never fetched the widget, so its template was unknown.
        listed = {"widgets": [{"slug": "load", "template": "progress", "fields": {"title": "Load", "percent": 40}}]}
        sent = []

        def fake_request(method, url, token, body=None, *_a, **_kw):
            if method == "GET":
                return 200, listed
            sent.append((method, url, body))
            return 200, {"ok": True, "widget": {"slug": "load"}}

        with mock.patch.object(hub, "_ctx", return_value=(("http://mm", "t", "u", "c"), None)), \
                mock.patch.object(hub, "_request", side_effect=fake_request):
            out = json.loads(hub.relay_hub_update({"slug": "load", "visual": "ring"}))
        self.assertTrue(out.get("ok"), out)
        self.assertEqual(sent[-1][2].get("visual"), {"chart": "ring"})

    def test_guidance(self):
        g = hub.SCHEMAS["relay_hub_post"]["description"]
        for words in ("96 pt", "compact card", "one bold value line", "value + unit", "the title alone", "no prefix",
                      "at a glance", "Never mirror an Apps widget", "never notifies", "send a message",
                      "One widget per topic", "relay_hub_update", "At most 2-3", "muted", "removed_by_person",
                      "after_removal", "expires_in", "Prefer a template", "Raw html", "relay_widget_snapshot(hub="):
            self.assertIn(words, g)
        self.assertIn("newest value", hub.SCHEMAS["relay_hub_update"]["description"])
        self.assertIn("replaces the whole widget", hub.SCHEMAS["relay_hub_post"]["description"])
        # The real run's lesson: verified status only, update in place, re-post only for a new template, remove when
        # done and known.
        for words in ("verified status", "an ETA that passed is not completion", "only when the template must change",
                      "the topic is done and the person knows"):
            self.assertIn(words, g)
        self.assertIn("only to change the template", hub.SCHEMAS["relay_hub_update"]["description"])
        self.assertIn("the person knows", hub.SCHEMAS["relay_hub_remove"]["description"])
        self.assertIn("removed", hub.SCHEMAS["relay_hub_list"]["description"])

    def test_skill(self):
        skill = ROOT / "skills" / "relay"
        ref = (skill / "references" / "hub.md").read_text()
        for words in ("What the person sees", "one compact card", "about 20 characters", "about 17", "no prefix",
                      "Демо · Состояние сервисов", "Сервисы", "An Apps widget instead", "the title alone",
                      "96 pt", "glanceable", "never notifies", "Never mirror", "One widget per topic", "2–3",
                      "muted", "removed_by_person", "stat", "progress", "list", "raw html", "build", "delivery",
                      "weather", "current task", "Apps widget", "chat widget", "never from your own estimate",
                      "an ETA that has passed is not completion", "only when the template must change",
                      "once the topic is done and the person knows"):
            self.assertIn(words, ref)
        main = (skill / "SKILL.md").read_text()
        self.assertRegex(main, r"(?m)^version: 0\.19\.1$")
        self.assertIn("compact card", main)
        # One budget wording everywhere (the skill, its reference, the post tool); option B (2026-12-07): no strict
        # 12-character rule, a long value takes the whole row.
        for text in (main, ref, hub.SCHEMAS["relay_hub_post"]["description"]):
            norm = " ".join(text.split())
            self.assertNotIn("values ≤12", norm)
            self.assertRegex(norm, r"(?i)titles (of )?about 18(-| to )20 characters")
            self.assertIn("2 × 14 Cyrillic or 2 × 16 Latin", norm)
            self.assertIn("whole row", norm)
            self.assertIn("short is better", norm.lower().replace("**", ""))
            self.assertIn("most important", norm.lower())
            for kind in ("spark", "ring", "bars", "icon"):
                self.assertIn(kind, norm)
        for words in ("no space for `%`", "**42%**", "**128 мс**", "**hub · 33%**", "**Thu**", "rows without a label are skipped",
                      "never in\nexponent form"):
            self.assertIn(words, ref)
        self.assertIn("references/hub.md", main)
        for name in ("relay_hub_post", "relay_hub_update", "relay_hub_remove", "relay_hub_list"):
            self.assertIn(name, main)


# MARK: live cards (server plugin 0.16.6, docs/relay-hub-live.md)


class LiveTests(Base):
    def post(self, **extra):
        args = {"slug": "pressure", "title": "Котёл", "template": "stat", "fields": {"value": "1.4", "unit": "бар"}}
        args.update(extra)
        return self.call(hub.relay_hub_post, args)

    def test_parse_live(self):
        P = hub.parse_live
        self.assertEqual(P({"app": "zont", "widget": "pressure"}), ({"app": "zont", "widget": "pressure"}, None))
        self.assertEqual(P({"app": "zont", "widget": "pressure", "every": "15m"})[0]["every"], 900)
        self.assertEqual(P({"app": "zont", "widget": "pressure", "every": "1h"})[0]["every"], 3600)
        self.assertEqual(P({"app": "zont", "widget": "pressure", "every": 300})[0]["every"], 300)
        self.assertEqual(P({"app": "zont", "widget": "pressure", "every": "24h"})[0]["every"], 86400)
        self.assertEqual(P("zont/pressure"), ({"app": "zont", "widget": "pressure"}, None))
        self.assertEqual(P('{"app": "zont", "widget": "pressure"}')[0], {"app": "zont", "widget": "pressure"})
        self.assertIs(P(None)[0], None)
        self.assertIs(P("none")[0], hub.CLEAR)
        for bad in ({"app": "zont"}, {"widget": "w"}, "zont", {"app": "a/b", "widget": "w"}, {"app": "z", "widget": "W!"},
                    {"app": "z", "widget": "w", "every": "4m"}, {"app": "z", "widget": "w", "every": "25h"},
                    {"app": "z", "widget": "w", "every": "soon"}, [1]):
            self.assertIsNotNone(P(bad)[1], bad)
        self.assertIn("5m to 24h", P({"app": "z", "widget": "w", "every": 60})[1])

    def test_post_live(self):
        out = self.post(live={"app": "zont", "widget": "pressure", "every": "30m"})
        self.assertTrue(out["ok"], out)
        body = self.sent("POST")[0][2]
        self.assertEqual(body["live"], {"app": "zont", "widget": "pressure", "every": 1800})
        self.assertEqual(out["live"], {"app": "zont", "widget": "pressure", "every": 1800})
        self.assertIn("relay.widget.card(", out["live_hint"])
        self.assertIn("until a phone runs the widget", out["live_hint"])
        self.assertIn("relay.widget.card &&", out["live_hint"])
        self.assertNotIn("warning", out)
        # No version yet: the server's warning comes through.
        out = self.post(slug="fresh", live="fresh/today")
        self.assertTrue(out["ok"], out)
        self.assertIn("no version yet", out["warning"])
        # Unknown names: the server's refusals, with the app's widget ids.
        out = self.post(live={"app": "nope", "widget": "x"})
        self.assertEqual(out["error"], "unknown_app")
        self.assertIn("relay_app_list", out["detail"])
        out = self.post(live={"app": "zont", "widget": "today"})
        self.assertEqual(out["error"], "unknown_widget")
        self.assertEqual(out["widgets"], ["pressure", "log"])
        self.assertIn("relay_app_push", out["detail"])

    def test_live_needs_a_template(self):
        out = self.call(hub.relay_hub_post, {"slug": "w", "title": "W", "html": "<b>x</b>", "live": "zont/pressure"})
        self.assertEqual(out["error"], "bad_args")
        self.assertIn("template", out["detail"])
        self.assertEqual(self.sent("POST"), [])

    def test_a_server_without_hub_live(self):
        self.plugin.live = False
        out = self.post(live="zont/pressure")
        self.assertEqual(out["error"], "not_supported")
        self.assertIn("update the server plugin", out["detail"])
        self.assertIn("0.16.6", out["detail"])
        self.assertEqual(self.sent("POST"), [])
        # A card without live still posts.
        self.assertTrue(self.post()["ok"])
        self.plugin.calls.clear()
        out = self.call(hub.relay_hub_update, {"slug": "pressure", "live": "zont/pressure"})
        self.assertEqual(out["error"], "not_supported")
        self.assertEqual(self.sent("PATCH"), [])
        # Once the server has it, the next call sees it (a missing feature is not remembered).
        self.plugin.live = True
        self.assertTrue(self.call(hub.relay_hub_update, {"slug": "pressure", "live": "zont/pressure"})["ok"])

    def test_an_unreachable_config_is_not_a_yes(self):
        # Review finding: an unreachable /v2/config counted as "supported", so an old server dropped live silently.
        real = self.plugin.__call__

        def config_down(method, url, token, body=None, timeout_s=60):
            if url.endswith("/v2/config"):
                return 0, {}
            return real(method, url, token, body, timeout_s)

        hub._FEATURES.clear()
        with mock.patch.object(hub, "_request", side_effect=config_down):
            out = self.post(live="zont/pressure")
        self.assertEqual(out["error"], "server_unreachable")
        self.assertIn("0.16.6", out["detail"])
        self.assertEqual(self.sent("POST"), [])
        with mock.patch.object(hub, "_request", side_effect=lambda m, u, *a, **k: (502, {}) if u.endswith("/v2/config") else real(m, u, *a, **k)):
            self.assertEqual(self.post(live="zont/pressure")["error"], "server_unreachable")
        # Reachable again: it goes through.
        self.assertTrue(self.post(live="zont/pressure")["ok"])

    def test_update_binds_and_unbinds(self):
        self.post()
        self.plugin.calls.clear()
        out = self.call(hub.relay_hub_update, {"slug": "pressure", "live": {"app": "zont", "widget": "pressure"}})
        self.assertTrue(out["ok"], out)
        self.assertEqual(self.sent("PATCH")[0][2]["live"], {"app": "zont", "widget": "pressure"})
        self.assertIn("relay.widget.card(", out["live_hint"])
        # The bot's own fields on a live card: told the next check replaces them.
        out = self.call(hub.relay_hub_update, {"slug": "pressure", "fields": {"caption": "норма"}})
        self.assertIn("next phone check", out["live_note"])
        out = self.call(hub.relay_hub_update, {"slug": "pressure", "live": "none"})
        self.assertTrue(out["ok"], out)
        self.assertIsNone(self.sent("PATCH")[-1][2]["live"])
        self.assertIn("unbound", out["live"])
        self.assertNotIn("live", self.plugin.widgets["pressure"])
        # An explicit null unbinds too (JSON null in the tool's arguments).
        upd, problem = hub.build_update({"slug": "pressure", "live": None}, {"template": "stat", "fields": {"value": 1}})
        self.assertEqual((upd, problem), ({"live": None}, None))
        self.call(hub.relay_hub_update, {"slug": "pressure", "live": "zont/pressure"})
        out = self.call(hub.relay_hub_update, {"slug": "pressure", "live": None})
        self.assertTrue(out["ok"], out)
        self.assertIsNone(self.sent("PATCH")[-1][2]["live"])
        self.assertNotIn("live", self.plugin.widgets["pressure"])
        # Absent: nothing about live is sent.
        upd, problem = hub.build_update({"slug": "pressure", "title": "Boiler"}, {"template": "stat", "fields": {"value": 1}})
        self.assertNotIn("live", upd)
        # Not on a raw html card, nor together with a switch to raw html.
        upd, problem = hub.build_update({"slug": "w", "live": "zont/pressure"}, {"template": None, "data": 1})
        self.assertIn("template", problem)
        upd, problem = hub.build_update({"slug": "w", "html": "<b>x</b>", "live": "zont/pressure"}, {"template": "stat"})
        self.assertIn("template", problem)

    def test_list_shows_the_checks(self):
        self.post(live="zont/pressure")
        self.post(slug="static")
        listed = {w["slug"]: w for w in self.call(hub.relay_hub_list)["widgets"]}
        self.assertEqual(listed["pressure"]["live"], {"app": "zont", "widget": "pressure", "every": 900})
        self.assertEqual(listed["pressure"]["checked"], "not checked by a phone yet")
        self.assertNotIn("checked", listed["static"])
        self.assertNotIn("live", listed["static"])
        self.plugin.widgets["pressure"]["checked_at"] = int((hub.time.time() - 600) * 1000)
        listed = {w["slug"]: w for w in self.call(hub.relay_hub_list)["widgets"]}
        self.assertEqual(listed["pressure"]["checked"], "checked 10 min ago")
        self.assertIn("checked_at", listed["pressure"])

    def test_schemas_and_guidance(self):
        for name in ("relay_hub_post", "relay_hub_update"):
            desc = hub.SCHEMAS[name]["parameters"]["properties"]["live"]["description"]
            for words in ("relay.widget.card(", "5m to 24h", "0.16.6", "template cards only"):
                self.assertIn(words, desc)
        g = hub.SCHEMAS["relay_hub_post"]["description"]
        for words in ("compact projection, not a mirror", "live={app, widget, every?}", "relay.widget.card(",
                      "only for sources only you can reach"):
            self.assertIn(words, g)
        self.assertIn("when a phone last checked", hub.SCHEMAS["relay_hub_list"]["description"])
        for words in ("relay.widget.card(fields, {at})", "relay.widget.needsPerson({blocker, url})",
                      "relay.widget.card &&", "older Relay builds"):
            self.assertIn(words, apps.WIDGET_GUIDANCE)

    def test_skill(self):
        skill = ROOT / "skills" / "relay"
        ref = (skill / "references" / "hub.md").read_text()
        live = ref[ref.index("## Live cards"):ref.index("## Templates (preferred)")]
        for words in ("0.16.6", "update the server plugin", "relay.widget.card(fields)", "{at: savedAt}",
                      "relay.widget.card && relay.widget.card(...)", "widget-only", "relay.widget.onRefresh",
                      "relay.fetch", "relay.browse", "only\nfor a source only you can reach", "`document.hidden` is true",
                      "`keep` on `relay.browse` is ignored", "`relay.agent` calls, `relay.event` and `relay.state` writes do nothing",
                      "relay.widget.needsPerson", "not checked by a phone yet", "⚠ sign\nin", "live=\"none\"",
                      "relay_hub_post(slug=\"pressure\"", "live={app: \"zont\", widget: \"pressure\""):
            self.assertIn(" ".join(words.split()), " ".join(live.split()), words)
        # The example widget fetches on load and in onRefresh and reports the card's fields.
        self.assertIn("relay.widget.onRefresh(refresh);\nrefresh();", live)
        self.assertIn('relay.widget.card && relay.widget.card({value: p.toFixed(1), unit: "бар"', live)
        self.assertIn('"page": false', live)
        rules = ref[ref.index("## Rules"):ref.index("## Live cards")]
        self.assertIn("is not a mirror", rules)
        self.assertIn("A value the phone can fetch is a live card", rules)
        apps_md = (skill / "references" / "apps.md").read_text()
        self.assertIn("relay.widget.card(fields, {at})", apps_md)
        self.assertIn("A Hub card instead of a scheduled push", apps_md)
        checks = (skill / "references" / "site-checks.md").read_text()
        self.assertIn("On a live Hub card", checks)
        self.assertIn("needs-person state is automatic", checks)
        self.assertIn("do not poll the site yourself", checks)
        main = (skill / "SKILL.md").read_text()
        self.assertIn("`references/hub.md`, \"Live cards\"", main)
        self.assertIn("plugin (0.36.1)", main)


# MARK: the smoke bot (tools/relay-hub-bot.py)


def _load_bot():
    path = ROOT.parent / "relay-hub-bot.py"
    spec = importlib.util.spec_from_file_location("relay_hub_bot", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class HubBotTests(unittest.TestCase):
    def setUp(self):
        self.bot = _load_bot()
        saved = {k: os.environ.get(k) for k in ("RELAY_BROWSER_MM_URL", "RELAY_BROWSER_MM_TOKEN", "RELAY_BROWSER_USER_ID",
                                                "RELAY_BROWSER_CHANNEL_ID", "HERMES_SESSION_PLATFORM")}

        def restore():
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        self.addCleanup(restore)

    def test_uses_the_hermes_templates(self):
        self.assertIs(self.bot.hub, hub)
        out = io.StringIO()
        self.assertEqual(self.bot.main(["html", "--template", "progress"], stdout=out), 0)
        self.assertEqual(out.getvalue().strip(), hub.render_template("progress"))

    def test_tool_args(self):
        ns = self.bot.parser().parse_args(["--user", "carol", "post", "--slug", "build", "--title", "CI", "--template", "stat",
                                           "--fields", '{"value": 1}', "--expires-in", "2h", "--link", "chat", "--after-removal"])
        self.assertEqual(self.bot.tool_args(ns), {"slug": "build", "title": "CI", "template": "stat", "fields": {"value": 1},
                                                  "expires_in": "2h", "link": "chat", "after_removal": True})
        ns = self.bot.parser().parse_args(["--user", "carol", "post", "--slug", "p", "--title", "P", "--fields", '{"value": 1}',
                                           "--live", "zont/pressure", "--visual", "ring"])
        self.assertEqual(self.bot.tool_args(ns)["live"], "zont/pressure")
        self.assertEqual(self.bot.tool_args(ns)["visual"], "ring")
        ns = self.bot.parser().parse_args(["update", "--slug", "w", "--html", "-", "--data", "21"])
        self.assertEqual(self.bot.tool_args(ns, io.StringIO("<b>x</b>")), {"slug": "w", "html": "<b>x</b>", "data": 21})

    def test_resolve_target(self):
        calls = []

        def request(method, url, token, body=None, timeout_s=0):
            calls.append((method, url, body))
            if url.endswith("/users/username/carol"):
                return 200, {"id": USER}
            if url.endswith("/users/me"):
                return 200, {"id": BOT}
            if url.endswith("/channels/direct"):
                return 201, {"id": CHANNEL}
            return 404, {}
        self.assertEqual(self.bot.resolve_target("http://mm/", "tok", "@carol", "dm", request), (USER, CHANNEL, None))
        self.assertEqual(calls[-1], ("POST", "http://mm/api/v4/channels/direct", [BOT, USER]))
        self.assertEqual(self.bot.resolve_target("http://mm", "tok", USER, CHANNEL, request), (USER, CHANNEL, None))
        self.assertIn("no user", self.bot.resolve_target("http://mm", "tok", "nobody", "dm", request)[2])
        self.assertIn("channel", self.bot.resolve_target("http://mm", "tok", USER, "town square", request)[2])

    def test_main_runs_the_tool_against_the_server(self):
        plugin = FakePlugin()
        out = io.StringIO()
        with mock.patch.object(hub, "_request", side_effect=lambda *a, **k: plugin(*a, **k)):
            code = self.bot.main(["--url", "http://mm", "--token", "tok", "--user", USER, "--channel", CHANNEL,
                                  "post", "--slug", "build", "--title", "CI", "--template", "stat", "--fields", '{"value": 7}'], stdout=out)
            self.assertEqual(code, 0, out.getvalue())
            self.assertEqual(os.environ["RELAY_BROWSER_USER_ID"], USER)
            body = plugin.calls[-1][2]
            self.assertEqual((body["user_id"], body["channel_id"], body["html"]), (USER, CHANNEL, hub.render_template("stat")))
            self.assertTrue(json.loads(out.getvalue())["ok"])
            out = io.StringIO()
            code = self.bot.main(["--url", "http://mm", "--token", "tok", "--user", USER, "--channel", CHANNEL,
                                  "update", "--slug", "nope", "--fields", '{"value": 8}'], stdout=out)
            self.assertEqual(code, 1)
            self.assertEqual(json.loads(out.getvalue())["error"], "hub_widget_not_found")
        out = io.StringIO()
        self.assertEqual(self.bot.main(["--url", "", "--token", "", "list"], stdout=out), 2)


RAIN_SPEC = {"v": 1, "track": {}, "lets": {}, "rules": [{"id": "now", "when": ["==", ["get", ["var", "data"], "now"], 1], "do": "show",
             "priority": 88, "size": "m", "reason": ["Дождь идет сейчас"]}],
             "otherwise": {"id": "otherwise", "do": "hide", "reason": ["Дождь не идет"]}, "group": None}


class ShowsNowTests(Base):
    """``visible`` says whether the card shows now under its own rules (owner report 2026-12-21: the rain card)."""

    def rain(self, now):
        return {"soon": 0, "wet": now, "now": now, "title": "Дождь · 16:56", "value": "идёт" if now else "нет", "caption": "Минск", "tone": "neutral"}

    def test_a_rain_card_hidden_by_its_rule_says_so(self):
        out = self.call(hub.relay_hub_post, {"slug": "rain", "title": "Дождь", "template": "stat", "fields": self.rain(0),
                                             "relevance": RAIN_SPEC, "live": {"app": "zont", "widget": "pressure", "every": 600}})
        self.assertTrue(out["ok"], out)
        self.assertIs(out["visible"], False)
        self.assertEqual(out["relevance"]["rule"], "otherwise")
        self.assertEqual(out["relevance"]["reason"], "Дождь не идет")
        self.assertIn("hide it now", out["hidden_now"])
        out = self.call(hub.relay_hub_update, {"slug": "rain", "fields": self.rain(1)})
        self.assertIs(out["visible"], True, out)
        self.assertEqual(out["relevance"]["rule"], "now")
        self.assertNotIn("hidden_now", out)
        out = self.call(hub.relay_hub_update, {"slug": "rain", "fields": self.rain(0)})
        self.assertIs(out["visible"], False, out)

    def test_the_source_form_an_agent_writes(self):
        spec = {"rules": [{"id": "now", "when": "data.now == 1", "do": "show", "reason": "Дождь идет сейчас"}],
                "otherwise": {"do": "hide", "reason": "Дождь не идет"}}
        out = self.call(hub.relay_hub_post, {"slug": "rain", "title": "Дождь", "template": "stat", "fields": self.rain(0), "relevance": spec})
        self.assertIs(out["visible"], False, out)
        self.assertEqual(out["relevance"]["reason"], "Дождь не идет")
        self.assertTrue(any("/v1/relevance?user_id=" in c[1] for c in self.plugin.calls), "the person's device zone is asked")
        out = self.call(hub.relay_hub_update, {"slug": "rain", "fields": self.rain(1)})
        self.assertIs(out["visible"], True, out)

    def test_without_rules_or_when_muted_nothing_changes(self):
        out = self.call(hub.relay_hub_post, {"slug": "plain", "title": "P", "template": "stat", "fields": {"value": 1}})
        self.assertIs(out["visible"], True)
        self.assertNotIn("relevance", out)
        self.plugin.muted = True
        out = self.call(hub.relay_hub_post, {"slug": "rain", "title": "Дождь", "template": "stat", "fields": self.rain(1), "relevance": RAIN_SPEC})
        self.assertIs(out["visible"], False)
        self.assertNotIn("relevance", out)  # muted: the rules are not the reason


if __name__ == "__main__":
    unittest.main()
