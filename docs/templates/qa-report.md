---
commit: <full sha of the build tested>
carried_from: -            # or an ancestor commit whose report this extends (then fill «Re-checked after fixes»)
branch: relay/<name>
spec: docs/<feature>.md
tier: T2
qa_agent: <name/model>
devices: qa-1 (iPhone 17 Pro, iOS 27.0, Mojo), qa-small (iPhone 17e)
runs: <run ids from ~/relay-builds/qa/runs>
---

# QA report: <feature> (<date>)

Narrative only: the gate reads the runner's JSON and the bug registry, not this file. Severity scale (one scale for
everyone): **blocker** (crash, data loss, a core flow cannot be done, the app does the wrong thing — «+» replacing
the tab), **major** (a flow works but wrong or confusing, visible defect in a main state, broken in RU/dark/AX
sizes), **minor** (polish, copy, edge layout), **polish**.

## Result

- Flows: N of M pass (list failing IDs). Scenarios written/updated: `tools/relay_qa/scenarios/<area>/…`.
- Bugs filed: B blockers, M majors, m minors (`qa.py bug list --area <area>`). Open blockers/majors: 0 / list.

## Flows

| Flow | Scenario | Result | Notes |
|---|---|---|---|
| AREA-F1 | `area/start-page` | pass | |
| AREA-F2 | `area/tab-plus-new-tab` | **fail** → BROW-001 | |

## Exploratory testing

What was tried beyond the flows, by checklist line (`docs/relay-qa-checklist.md`): wrong orders, double taps, back
mid-way, rotation, interrupts, offline, long RU strings, the «things this could break» list. One line each: what was
done, what happened.

## Bugs

| ID | Sev | Kind | Title | Scenario (red on bad build) | Status |
|---|---|---|---|---|---|
| BROW-001 | blocker | func | «+» replaces the current tab | `browser/tab-plus-new-tab` | fixed in <sha>, green |

## Re-checked after fixes

(For a carried report: the fix commits, the flows and scenarios re-run on the new build, results.)

## Not tested, and why

Anything in the spec's flows or checklist that could not be run (no device, needs the owner's account, Android
pending), so the coordinator knows the risk.
