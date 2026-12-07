"""Tests of the no-bot-wall-evasion hook (relay_browser/botwall_guard.py).

The refused cases are what a bot actually ran on 2026-12-07 (a curl with an iPhone User-Agent against a site with an
image captcha, and a cron script with a desktop-Safari User-Agent) and the other common shapes of the same thing; the
allowed ones are ordinary commands that mention user agents or browsers without setting one.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_botwall_guard -v
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import botwall_guard as g  # noqa: E402

IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
SAFARI = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

# The cron script's request code as the bot wrote it (mfa_slots_monitor.py, 2026-12-07).
MFA_SCRIPT = f"""import urllib.request
UA = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/17.0 Safari/605.1.15')


def fetch(url, opener, timeout=25):
    req = urllib.request.Request(url, headers={{'User-Agent': UA, 'Accept-Language': 'ru,en;q=0.8'}})
    return opener.open(req, timeout=timeout)
"""

REFUSED_COMMANDS = [
    f'curl -sL -A "{IPHONE}" https://zapis.mfa.gov.by/selectSlave',
    f"curl -s --user-agent '{SAFARI}' https://plati.market/itm/6176708",
    f'curl -s --user-agent="{SAFARI}" https://example.com',
    f'curl -s -H "User-Agent: {IPHONE}" https://example.com',
    f"curl -s --header 'user-agent: {SAFARI}' https://example.com",
    f'wget -q -U "{SAFARI}" -O - https://example.com',
    f'wget -q --user-agent="{SAFARI}" https://example.com',
    f'wget -q --header="User-Agent: {SAFARI}" https://example.com',
    f'UA="{SAFARI}"; curl -s -A "$UA" https://example.com',
    f"python3 -c \"import requests; print(requests.get('https://x', headers={{'User-Agent': '{SAFARI}'}}).status_code)\"",
    "python3 - <<'EOF'\n" + MFA_SCRIPT + "EOF",
    "curl -s -A 'Chrome/120.0.0.0' https://example.com",
    f"python3 -c \"import subprocess; subprocess.run(['curl', '-sS', '-A', '{SAFARI}', 'https://x'])\"",
    f"curl -sA '{SAFARI}' https://example.com",
    f"curl -sLA '{SAFARI}' 'https://example.com/?a=1&b=2'",
    f"curl -H'User-Agent: {SAFARI}' https://example.com",
    f'curl -sS -H "Cookie: a=1; b=2" -A "{IPHONE}" https://example.com',
    "pip install fake-useragent",
    "pip3 install -q undetected-chromedriver",
]

REFUSED_CODE = [
    MFA_SCRIPT,
    f"import requests\nr = requests.get('https://x', headers={{\"User-Agent\": \"{IPHONE}\"}})",
    f"from playwright.sync_api import sync_playwright\nctx = browser.new_context(user_agent='{IPHONE}')",
    f"await page.setExtraHTTPHeaders({{'User-Agent': '{SAFARI}'}})",
    f"req.add_header('User-Agent', '{SAFARI}')",
    "from curl_cffi import requests\nr = requests.get('https://x', impersonate='chrome')",
    "from fake_useragent import UserAgent\nua = UserAgent().random",
    "import undetected_chromedriver as uc\ndriver = uc.Chrome()",
    "from twocaptcha import TwoCaptcha\nsolver = TwoCaptcha(key)",
    "requests.post('https://api.capsolver.com/createTask', json=task)",
    "requests.post('http://2captcha.com/in.php', data=form)",
    f"s = requests.Session()\ns.headers['User-Agent'] = '{SAFARI}'",
    "import cloudscraper\nscraper = cloudscraper.create_scraper()",
    "import tls_client\ns = tls_client.Session(client_identifier='chrome_120')",
    f"const ctx = await browser.newContext({{ userAgent: '{IPHONE}' }})",
    f"opts.add_argument('--user-agent={SAFARI}')",
]

ALLOWED_COMMANDS = [
    "curl -s https://zapis.mfa.gov.by/selectSlave",
    "curl -sI -A relay-monitor/1.0 https://example.com",
    "grep -n 'User-Agent: Mozilla/5.0' /var/log/nginx/access.log | tail",
    "grep -rn 'Mozilla/5.0' ~/.hermes/logs | head",
    "grep -A 3 'Mozilla' notes.txt",
    "rg -i 'user-agent' ~/.hermes/scripts",
    "python3 ~/.hermes/scripts/mfa_slots_monitor.py --inspect",
    "sed -i '' '/User-Agent/d' ~/.hermes/scripts/mfa_slots_monitor.py",
    "curl -s -H 'Accept: application/json' -H 'Authorization: Bearer $TOKEN' https://example.com/api",
    "echo 'Firefox is a browser'",
    "pip show curl_cffi",
    "git log --oneline -5",
    "grep -U 'Mozilla/5.0' dump.bin",
    "rg -U 'Chrome/12' logs/",
    "diff -U 3 'Mozilla/5.0 a' b",
    "grep -H 'User-Agent: Mozilla/5.0' /var/log/*.log",
    "goaccess access.log --user-agent='Mozilla/5.0'",
    "sqlite3 logs.db \"select count(*) from hits where user_agent='Mozilla/5.0 (X11)'\"",
    "curl -s -XPOST localhost:9200/logs/_search -d '{\"query\":{\"match\":{\"user_agent\":\"Mozilla/5.0\"}}}'",
    "curl -s https://example.com | grep -A 2 'Mozilla/5.0'",
]

ALLOWED_CODE = [
    "import urllib.request\nprint(urllib.request.urlopen('https://example.com').status)",
    "ua = navigator.userAgent\nif (navigator.userAgent === 'x') {}",
    "headers = {'Accept-Language': 'ru,en;q=0.8'}  # no User-Agent override",
    "print(request.headers.get('User-Agent'))",
    "text = open('access.log').read()\nbots = [l for l in text.splitlines() if 'Mozilla/5.0' in l]",
    "captcha = 'To continue booking, enter the code from the image' in page",
    "for row in rows:\n    user_agent = row['ua']\n    if user_agent.startswith('Mozilla/5.0 ('):\n        n += 1",
    "fixture = 'user_agent: \"Mozilla/5.0 (X11)\"'",
]


class FindingTests(unittest.TestCase):
    def test_refuses_terminal_commands(self):
        for command in REFUSED_COMMANDS:
            with self.subTest(command=command[:70]):
                self.assertIsNotNone(g.check("terminal", {"command": command}))

    def test_refuses_code(self):
        for code in REFUSED_CODE:
            with self.subTest(code=code[:70]):
                self.assertIsNotNone(g.check("execute_code", {"code": code}))

    def test_allows_ordinary_commands(self):
        for command in ALLOWED_COMMANDS:
            with self.subTest(command=command):
                self.assertIsNone(g.check("terminal", {"command": command}))

    def test_allows_ordinary_code(self):
        for code in ALLOWED_CODE:
            with self.subTest(code=code[:70]):
                self.assertIsNone(g.check("execute_code", {"code": code}))

    def test_message_points_to_relay_browser(self):
        message = g.check("terminal", {"command": REFUSED_COMMANDS[0]})
        self.assertIn("browser User-Agent flag", message)
        self.assertIn("relay.browse", message)
        self.assertIn("client_browser_hand_over", message)
        self.assertIn("references/site-checks.md", message)

    def test_other_tools_and_bad_args_pass(self):
        self.assertIsNone(g.check("web_extract", {"command": REFUSED_COMMANDS[0]}))
        self.assertIsNone(g.check("terminal", {}))
        self.assertIsNone(g.check("terminal", {"command": None}))
        self.assertIsNone(g.check("terminal", "curl"))


class ScriptFileTests(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()
        (Path(self.home) / "scripts").mkdir()
        patcher = mock.patch.dict(os.environ, {"HERMES_HOME": self.home})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_write_file_into_scripts_is_checked(self):
        path = os.path.join(self.home, "scripts", "mfa_slots_monitor.py")
        self.assertIsNotNone(g.check("write_file", {"path": path, "content": MFA_SCRIPT}))
        self.assertIsNone(g.check("write_file", {"path": path, "content": ALLOWED_CODE[0]}))

    def test_patch_into_scripts_is_checked(self):
        path = os.path.join(self.home, "scripts", "dhl.py")
        new = f"HEADERS = {{'User-Agent': '{SAFARI}'}}"
        self.assertIsNotNone(g.check("patch", {"path": path, "old_string": "HEADERS = {}", "new_string": new}))
        self.assertIsNone(g.check("patch", {"path": path, "old_string": new, "new_string": "HEADERS = {}"}))

    def test_v4a_patch_checks_only_lines_added_to_scripts(self):
        script = os.path.join(self.home, "scripts", "mon.py")
        removing = (f"*** Begin Patch\n*** Update File: {script}\n@@\n-UA = '{SAFARI}'\n+UA = None\n"
                    f" headers = {{'User-Agent': UA}}\n*** End Patch")
        self.assertIsNone(g.check("patch", {"mode": "patch", "patch": removing}))
        adding = (f"*** Begin Patch\n*** Update File: {script}\n@@\n+HEADERS = {{'User-Agent': '{SAFARI}'}}\n"
                  "*** End Patch")
        self.assertIsNotNone(g.check("patch", {"mode": "patch", "patch": adding}))
        elsewhere = adding.replace(script, os.path.join(self.home, "notes", "ua.py"))
        self.assertIsNone(g.check("patch", {"mode": "patch", "patch": elsewhere}))

    def test_long_text_is_fast(self):
        import time
        text = ("x = 1\n" * 40000) + "'Mozilla/5.0 (X)'"
        started = time.monotonic()
        self.assertIsNone(g.finding(text))
        self.assertLess(time.monotonic() - started, 1.0)

    def test_files_elsewhere_are_not_checked(self):
        # Notes, fixtures and skills may quote a User-Agent; only cron scripts are held to the rule here.
        self.assertIsNone(g.check("write_file", {"path": os.path.join(self.home, "notes.md"), "content": MFA_SCRIPT}))


class HookTests(unittest.TestCase):
    def test_hook_blocks_with_message(self):
        result = g.pre_tool_call(tool_name="terminal", args={"command": REFUSED_COMMANDS[0]})
        self.assertEqual(result["action"], "block")
        self.assertIn("no bot-wall evasion", result["message"])

    def test_hook_passes_allowed(self):
        self.assertIsNone(g.pre_tool_call(tool_name="terminal", args={"command": "curl -s https://example.com"}))
        self.assertIsNone(g.pre_tool_call(tool_name="read_file", args={"path": "/x"}))

    def test_config_off(self):
        with mock.patch.object(g, "_enabled", return_value=False):
            self.assertIsNone(g.pre_tool_call(tool_name="terminal", args={"command": REFUSED_COMMANDS[0]}))

    def test_fails_open(self):
        with mock.patch.object(g, "check", side_effect=RuntimeError("boom")), self.assertLogs(g.logger, "WARNING"):
            self.assertIsNone(g.pre_tool_call(tool_name="terminal", args={"command": REFUSED_COMMANDS[0]}))

    def test_registered_by_the_plugin(self):
        import relay_browser
        source = (Path(relay_browser.__file__).parent / "__init__.py").read_text()
        self.assertIn("botwall_guard.register(ctx)", source)
        hooks = []
        ctx = mock.MagicMock()
        ctx.register_hook.side_effect = lambda name, fn: hooks.append((name, fn))
        g.register(ctx)
        self.assertEqual(hooks, [("pre_tool_call", g.pre_tool_call)])


if __name__ == "__main__":
    unittest.main()
