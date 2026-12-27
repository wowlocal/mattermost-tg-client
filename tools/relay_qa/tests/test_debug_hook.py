"""QA's short widget timelines must not exist in a release build: every line that names them is inside #if DEBUG."""
import os
import re
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
FILES = ["Telegram/RelayLiveActivity/RelayHomeExtensionSync.swift", "Telegram/RelayLiveActivity/RelayHomeWidget.swift",
         "submodules/TelegramUI/Sources/RelayDebugNav.swift"]


def outside_debug(text, pattern):
    """The code lines matching `pattern` that a build without DEBUG compiles."""
    stack, out = [], []
    for n, line in enumerate(text.split("\n"), 1):
        s = line.strip()
        if s.startswith("#if"):
            stack.append(s == "#if DEBUG")
        elif s.startswith("#else") or s.startswith("#elseif"):
            stack[-1] = False
        elif s.startswith("#endif"):
            stack.pop()
        elif re.search(pattern, s) and not s.startswith("//") and True not in stack:
            out.append((n, s))
    return out


class Hook(unittest.TestCase):
    def test_the_check_sees_a_leak(self):
        self.assertEqual([(4, "x")], outside_debug("#if DEBUG\nx\n#else\nx\n#endif", "x"))

    def test_only_in_debug(self):
        for f in FILES:
            path = os.path.join(REPO, f)
            if not os.path.exists(path):
                self.skipTest("a sparse checkout without %s" % f)
            with open(path) as fh:
                text = fh.read()
            self.assertRegex(text, "debug-timeline|debugTimelineSeconds")
            self.assertEqual([], outside_debug(text, "debug-timeline|debugTimelineSeconds|homeTimeline"), f)


if __name__ == "__main__":
    unittest.main()
