"""Telegram-parity lint (docs/relay-pipeline.md, decision 10; ~/relay-builds/qa/TELEGRAM-PARITY.md).

Flags, in Relay Swift sources changed since BASE (or in the paths given), constructs that bypass the fork's own
Telegram components, theme, motion and haptics. Each hit is a candidate for the UX reviewer: either the code moves to
the Telegram component or the spec's «Telegram reference» table says why not.

  qa.py paritylint [BASE]                   # changed files since BASE (default relay/agent-browser)
  python3 paritylint.py --all               # every Relay module (the backlog)
"""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
try:  # the worktree it is run from (so a feature branch can be linted with the pipeline's copy)
    REPO = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True, stderr=subprocess.DEVNULL).strip()
except Exception:  # noqa: BLE001
    REPO = os.path.dirname(os.path.dirname(HERE))
# Relay's own code; Telegram's modules are the reference, not the subject.
RELAY_PATHS = ("submodules/Relay", "submodules/Mattermost", "submodules/BrowserUI/Sources/Relay",
               "submodules/TelegramUI/Components/Relay", "Telegram/RelayLiveActivity")
RULES = [
    ("system-alert", r"\bUIAlertController\b", "Telegram uses textAlertController / ActionSheetController"),
    ("system-menu", r"\bUIMenu\b|\bUIAction\(|\bUIContextMenuInteraction\b",
     "Telegram long-press menus are ContextController (with preview)"),
    ("system-button", r"UIButton\.Configuration|UIButton\(type: \.system\)", "Telegram buttons: ButtonComponent / "
     "SolidRoundedButtonNode / GlassBarButtonComponent"),
    ("system-color", r"UIColor\.(label|secondaryLabel|systemBackground|secondarySystemBackground|systemBlue|systemRed|"
     r"systemGray\w*|link|separator)\b|\.systemBlue\b",
     "colours come from PresentationTheme (dark/light, custom themes, accent)"),
    ("hardcoded-color", r"UIColor\(red:|UIColor\(white:|UIColor\(rgb: 0x", "colours come from PresentationTheme"),
    ("system-font", r"UIFont\.systemFont\(|UIFont\.boldSystemFont\(|\.preferredFont\(",
     "fonts come from Font.regular/medium/semibold and the presentation font size"),
    ("raw-animation", r"UIView\.animate\(|UIViewPropertyAnimator\(",
     "motion: ContainedViewLayoutTransition / ComponentTransition with Telegram's spring curves"),
    ("raw-haptic", r"UI(Impact|Selection|Notification)FeedbackGenerator\(", "haptics: Telegram's HapticFeedback"),
    ("system-sheet", r"UISheetPresentationController|\.sheetPresentationController", "Telegram's sheet presentation"),
]


def changed_files(base):
    out = subprocess.check_output(["git", "diff", "--name-only", "%s...HEAD" % base, "--", "*.swift"], cwd=REPO,
                                  text=True)
    files = [f for f in out.split() if f.startswith(RELAY_PATHS)]
    # uncommitted work too
    out = subprocess.check_output(["git", "status", "--porcelain", "--", "*.swift"], cwd=REPO, text=True)
    files += [line[3:] for line in out.splitlines() if line[3:].startswith(RELAY_PATHS)]
    return sorted(set(f for f in files if os.path.exists(os.path.join(REPO, f))))


def all_files():
    out = subprocess.check_output(["git", "ls-files", "--", "*.swift"], cwd=REPO, text=True)
    return [f for f in out.split() if f.startswith(RELAY_PATHS)]


def lint(files):
    hits = []
    for f in files:
        with open(os.path.join(REPO, f), errors="replace") as fh:
            for n, line in enumerate(fh, 1):
                if line.strip().startswith("//"):
                    continue
                for rule, pattern, why in RULES:
                    if re.search(pattern, line):
                        hits.append((rule, f, n, line.strip()[:110], why))
    return hits


def main(base="relay/agent-browser", every=False):
    files = all_files() if every else changed_files(base)
    hits = lint(files)
    by_rule = {}
    for rule, f, n, text, why in hits:
        by_rule.setdefault((rule, why), []).append("%s:%d  %s" % (f, n, text))
    for (rule, why), where in sorted(by_rule.items()):
        print("%s (%d) — %s" % (rule, len(where), why))
        for w in where[:12]:
            print("    " + w)
        if len(where) > 12:
            print("    … %d more" % (len(where) - 12))
    print("%d files, %d candidates" % (len(files), len(hits)))
    return 0


if __name__ == "__main__":
    if "--all" in sys.argv:
        sys.exit(main(every=True))
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "relay/agent-browser"))
