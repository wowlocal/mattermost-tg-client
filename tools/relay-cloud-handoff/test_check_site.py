"""The release check must fail closed even when a migration kept the account."""
import copy
import unittest

from check_site import CASES, REQUIRED, inspect


def sample(scenario):
    def item(path, ip="2"):
        return {"route": path, "peer": "127.0.0." + ip, "order": ["Host", "Cookie"],
                "request": {"Host": "127.0.0.1"}, "http": "1.1", "wire": "headers",
                "auth": True, "same_cookie_key": "jar", "data": dict.fromkeys(REQUIRED, "same")}
    return [item("/start/test"), item("/app/test"), item("/observe/test/load")] + [
        item("/observe/test/check", n) for n in CASES[scenario][0]
    ]


class SiteComparisonTests(unittest.TestCase):
    def test_scenarios(self):
        for scenario in CASES:
            with self.subTest(scenario=scenario):
                self.assertTrue(inspect(sample(scenario), "test", scenario)["only_ip"])

    def test_only_the_deliberate_edit_may_differ(self):
        items = sample("continuous")
        for item in items[-2:]:
            item["data"]["form"] = "new text"
        self.assertTrue(inspect(items, "test", "continuous")["only_ip"])
        changed = copy.deepcopy(items)
        for item in changed[-2:]:
            item["data"]["platform"] = "other"
        self.assertFalse(inspect(changed, "test", "continuous")["only_ip"])
        items[-2]["data"]["form"] = "unexpected"
        self.assertFalse(inspect(items, "test", "continuous")["only_ip"])

    def test_page_and_http_evidence_are_both_required(self):
        base = sample("choice")
        for key, changed in (("peer", "127.0.0.2"), ("auth", False), ("same_cookie_key", "different"),
                             ("request", {"Host": "localhost"}), ("order", ["Cookie", "Host"]),
                             ("http", "2.0"), ("wire", "other"), ("data", {})):
            with self.subTest(key=key):
                items = copy.deepcopy(base)
                items[-2][key] = changed
                self.assertFalse(inspect(items, "test", "choice")["only_ip"])
        for field in REQUIRED:
            with self.subTest(field=field):
                items = copy.deepcopy(base)
                items[-2]["data"][field] = "unexpected"
                self.assertFalse(inspect(items, "test", "choice")["only_ip"])

    def test_navigation_or_no_evidence_fails(self):
        items = sample("choice")
        for changed in ([], items[:-1], items + [items[1]], items + [items[2]]):
            self.assertFalse(inspect(changed, "test", "choice")["only_ip"])
        self.assertFalse(inspect(items, "tes", "choice")["only_ip"])


if __name__ == "__main__":
    unittest.main()
