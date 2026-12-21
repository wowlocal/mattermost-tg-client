"""Tests of how a widget's link opens (relay_browser/links.py, docs/relay-inline-widgets.md "Links"): the open values,
the fragment marker, the details template's link button, relay_widget_post's relay.openLink helper and the Hub /
Home Screen card links.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_links -v
"""

from __future__ import annotations

import os
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

from relay_browser import hub, links  # noqa: E402
from relay_browser import widget_templates as T  # noqa: E402


class OpenValueTests(unittest.TestCase):
    def test_modes_and_default(self):
        self.assertEqual(links.parse_open(None), (None, None))
        self.assertEqual(links.parse_open(""), (None, None))
        for mode in links.OPEN_MODES:
            self.assertEqual(links.parse_open(mode), (mode, None))
        self.assertEqual(links.parse_open("In-App"), ("in_app", None))
        self.assertEqual(links.parse_open("browser"), ("external", None))
        self.assertEqual(links.parse_open("deeplink"), ("app", None))
        mode, problem = links.parse_open("popup")
        self.assertIsNone(mode)
        self.assertIn("in_app", problem)


class MarkerTests(unittest.TestCase):
    def test_in_app_leaves_the_url(self):
        self.assertEqual(links.with_marker("https://a.example/x", "in_app"), "https://a.example/x")
        self.assertEqual(links.with_marker("https://a.example/x", None), "https://a.example/x")

    def test_marker_without_and_with_a_fragment(self):
        self.assertEqual(links.with_marker("https://a.example/x?q=1", "external"),
                         "https://a.example/x?q=1#relay-open=external")
        self.assertEqual(links.with_marker("https://a.example/#/route", "app"), "https://a.example/#/route&relay-open=app")
        self.assertEqual(links.with_marker("https://a.example/#", "app"), "https://a.example/#relay-open=app")

    def test_split_round_trips(self):
        for url in ("https://a.example/x", "https://a.example/x?q=1", "https://a.example/#/route", "https://a.example/#a&b"):
            for mode in ("external", "app"):
                self.assertEqual(links.split_marker(links.with_marker(url, mode)), (url, mode))
        self.assertEqual(links.split_marker("https://a.example/#top"), ("https://a.example/#top", None))
        self.assertEqual(links.split_marker("https://a.example/"), ("https://a.example/", None))

    def test_unknown_marker_is_in_app_and_stripped(self):
        self.assertEqual(links.split_marker("https://a.example/#relay-open=popup"), ("https://a.example/", "in_app"))

    def test_marker_is_replaced(self):
        self.assertEqual(links.with_marker("https://a.example/#relay-open=app", "external"),
                         "https://a.example/#relay-open=external")
        self.assertEqual(links.with_marker("https://a.example/#relay-open=app", "in_app"), "https://a.example/")

    def test_widget_link_rules(self):
        self.assertEqual(links.widget_link("https://a.example/", "external"), ("https://a.example/#relay-open=external", None))
        self.assertIsNotNone(links.widget_link("http://a.example/", None)[1])
        self.assertIsNotNone(links.widget_link("tel:+100", "app")[1])
        long = "https://a.example/" + "x" * 230
        self.assertIsNone(links.widget_link(long, None)[1])
        self.assertIn("marker", links.widget_link(long, "external")[1])
        # The runtime counts a non-ASCII character as its percent-encoded bytes (Москва = 6 letters, 36 characters).
        self.assertEqual(links.runtime_length("https://a.example/Москва"), len("https://a.example/") + 36)
        cyr = "https://ru.wikipedia.org/wiki/" + "Ж" * 40
        self.assertLess(len(cyr), 256)
        self.assertIsNotNone(links.widget_link(cyr, None)[1])
        self.assertIsNotNone(links.widget_link("https://t.me/relay", None)[1])
        self.assertIsNone(links.widget_link("https://not-t.me.example/", None)[1])


class DetailsTemplateTests(unittest.TestCase):
    def render(self, link):
        data = {"title": "Lisbon", "rows": [{"label": "Rating", "value": "4.7"}], "link": link}
        out = T.build("details", data, caption="Lisbon is rated 4.7, the best of the three.")
        out.setdefault("errors", [] if out.get("ok") else [out.get("error")])
        out["text"] = out.get("text_fallback")
        return out

    def script_url(self, html):
        m = re.search(r'U="([^"]*)"', html)
        self.assertIsNotNone(m, html[-400:])
        return m.group(1)

    def test_default_link_opens_in_app(self):
        out = self.render({"label": "Map", "url": "https://maps.example/lisbon"})
        self.assertEqual(out.get("errors") or [], [])
        self.assertEqual(self.script_url(out["html"]), "https://maps.example/lisbon")

    def test_external_and_app_carry_the_marker(self):
        out = self.render({"label": "Map", "url": "https://maps.example/lisbon", "open": "external"})
        self.assertEqual(out.get("errors") or [], [])
        self.assertEqual(self.script_url(out["html"]), "https://maps.example/lisbon#relay-open=external")
        out = self.render({"label": "Map", "url": "https://maps.example/l#pin", "open": "app"})
        self.assertEqual(self.script_url(out["html"]), "https://maps.example/l#pin&relay-open=app")

    def test_bad_open_and_scheme_are_refused(self):
        self.assertTrue(self.render({"label": "Map", "url": "https://maps.example/", "open": "popup"}).get("errors"))
        self.assertTrue(self.render({"label": "Call", "url": "tel:+100", "open": "app"}).get("errors"))

    def test_text_fallback_shows_the_plain_url(self):
        out = self.render({"label": "Map", "url": "https://maps.example/lisbon", "open": "external"})
        self.assertNotIn("relay-open", out.get("text") or "")


class WidgetHelperTests(unittest.TestCase):
    def test_added_only_when_called(self):
        html = "<div id=b>Go</div><script>b.onclick=function(){relay.openLink('https://a.example/',{open:'external'})}</script>"
        out, added = links.add_open_link_helper(html)
        self.assertTrue(added)
        self.assertTrue(out.startswith("<div id=b>Go</div>" + links.OPEN_LINK_HELPER))
        plain = "<script>TW.openLink('https://a.example/')</script>"
        self.assertEqual(links.add_open_link_helper(plain), (plain, False))

    def test_not_added_when_the_widget_defines_it(self):
        html = "<script>relay.openLink=function(){};relay.openLink('https://a.example/')</script>"
        self.assertEqual(links.add_open_link_helper(html), (html, False))

    def test_helper_marks_like_python(self):
        # The JS helper's marker logic, mirrored: a fragment gets &, none gets #, in_app nothing.
        helper = links.OPEN_LINK_HELPER
        self.assertIn("u.slice(h).replace(/([#&])relay-open=[^&#]*$/,'')", helper)
        self.assertIn("'relay-open='+m", helper)
        self.assertIn("m==='external'||m==='app'", helper)


class CardLinkTests(unittest.TestCase):
    def test_old_forms_unchanged(self):
        self.assertEqual(hub.parse_link("https://ci.example/run/7"), ({"url": "https://ci.example/run/7"}, None))
        self.assertEqual(hub.parse_link({"url": "https://ci.example/run/7"}), ({"url": "https://ci.example/run/7"}, None))
        self.assertEqual(hub.parse_link("app:notes"), ({"app": "notes"}, None))

    def test_open_external_and_app(self):
        self.assertEqual(hub.parse_link({"url": "https://ci.example/run/7", "open": "external"}),
                         ({"url": "https://ci.example/run/7#relay-open=external", "open": "external"}, None))
        self.assertEqual(hub.parse_link({"url": "https://ci.example/", "open": "in_app"}), ({"url": "https://ci.example/"}, None))

    def test_app_schemes(self):
        self.assertEqual(hub.parse_link({"url": "spotify:track:42", "open": "app"}),
                         ({"url": "spotify:track:42", "open": "app"}, None))
        self.assertEqual(hub.parse_link("tel:+1555"), ({"url": "tel:+1555", "open": "app"}, None))
        self.assertIsNotNone(hub.parse_link({"url": "spotify:track:42", "open": "external"})[1])
        self.assertIsNotNone(hub.parse_link({"url": "javascript:alert(1)"})[1])
        self.assertIsNotNone(hub.parse_link({"url": "file:///etc/hosts", "open": "app"})[1])

    def test_open_without_url_or_bad_value(self):
        self.assertIsNotNone(hub.parse_link({"chat": True, "open": "external"})[1])
        self.assertIsNotNone(hub.parse_link({"url": "https://a.example/", "open": "popup"})[1])

    def test_report_strips_the_marker(self):
        self.assertEqual(links.strip_for_report({"url": "https://a.example/#relay-open=app"}),
                         {"url": "https://a.example/", "open": "app"})
        self.assertEqual(links.strip_for_report({"url": "https://a.example/"}), {"url": "https://a.example/"})
        self.assertEqual(links.strip_for_report({"chat": True}), {"chat": True})


if __name__ == "__main__":
    unittest.main()
