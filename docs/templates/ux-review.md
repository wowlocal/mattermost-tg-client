---
commit: <full sha of the build reviewed>
carried_from: -
branch: relay/<name>
spec: docs/<feature>.md
reviewer: <name/model>
runs: <matrix run ids>     # qa.py run --matrix ux
design_source: ~/prototypes/<lab>/screens/png
---

# UX review: <feature> (<date>)

Narrative only: findings go into the bug registry (`qa.py bug add --kind ux|parity|a11y`), the gate reads that.

**Major rubric** (anything else is minor or polish): the finding has an objective class — *unreachable*, *covered*
(by the keyboard, a bar, another control), *truncated primary text*, *wrong component* (not Telegram's),
*broken in dark / RU / AX sizes*, *wrong behaviour versus Telegram* — and a screenshot (pair).

## Verdict

Pass / pass with minors / **fail** (open majors: …).

## Against the design

Per state: the shot, the mockup, the differences that matter (layout, hierarchy, copy, missing elements). Link the
side-by-side images (`<run>/pixdiff/…`) when there is a baseline.

## Telegram parity

Required section. For each surface in the spec's «Telegram reference» table, side by side with the native screen
(reference captures: `~/relay-builds/qa/telegram-reference/`):

| Surface | Telegram reference | Component | Motion | Haptics | Typography / colours | Behaviour | Verdict |
|---|---|---|---|---|---|---|---|
| Tab overview | minimized browsers | custom UIView ✗ | linear fade ✗ (recording) | none ✗ | ok | long-press = UIMenu ✗ | major |

Evidence: `qa.py paritylint <base>` output for the changed files; screen recordings (`qa.py record`) cut into frame
strips beside the reference for motion; the code's use of `HapticFeedback` for haptics.

## Heuristics

Tap targets (≥ 44 pt), truncation, overlaps, alignment and spacing (Telegram's insets: 16 pt sides, list rows 44/
60/76), contrast (WCAG AA for text), the keyboard covering fields, hidden or undiscoverable controls, empty / loading
/ error states, Russian text (tone, capitalisation like Telegram's, no English leftovers, plurals), iOS patterns
(back swipe, sheet drag, pull-down). Start from `qa.py lint <run>` candidates; confirm or drop each.

## Accessibility

VoiceOver labels and traits on every control (lint `no-label`, `not-a-button`), Dynamic Type at AX-XL (nothing
clipped, layout still usable), contrast.

## Baselines

States whose tree diff changed or are new: approved (`qa.py treediff <run> --approve`) or filed as bugs. List them.
