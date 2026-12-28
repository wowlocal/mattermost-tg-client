# Relay development pipeline (2026-12-14)

Owner: «rebuild the pipeline so we have no obvious bugs. UI/UX and everything else» and «the app must feel perfectly
like Telegram» (`~/relay-builds/qa/TELEGRAM-PARITY.md`).

## Why the old pipeline let bugs through

Browser v3 passed 69/69 scripted checks and shipped with «+» in the tab overview replacing the current tab. The checks
were written by the agent that wrote the code, drove the app through the debug remote (`state tabs-tap group=…`)
instead of the controls a person touches, and asserted the designed state of each screen. The spec said only "«+»
(new start page)", so nobody asked what must still be true after it. Nobody tapped «+», nobody counted the tabs, and
the coordinator released on the author's word.

Three changes:

1. **Different eyes.** The tester did not write the code and tests from a spec whose flows carry post-conditions.
2. **Real input.** QA touches the app only as a person does: taps on identifiers, labels or visible text, typing,
   swipes, system buttons. The debug remote is for *setup* only (seeding a task, a background tab).
3. **A gate that refuses.** Release is a script that checks runner-written evidence bound to the exact commit.

## Stages

| # | Stage | Who (model) | Artifact |
|---|---|---|---|
| 1 | Spec with acceptance flows | feature lead (Opus high) | `docs/<feature>.md` from `docs/templates/feature-spec.md` |
| 1b | Plan review (T2 only) | one reviewer (Fable high) | «Review and decisions» in the spec |
| 2 | Code + unit/contract tests | feature lead (Opus high) | code, tests; `tools/relay_qa/unit.sh` → `unit.json` |
| 2b | Code review | one fresh Opus, light | fixes on the branch |
| 3 | Black-box QA | QA agent (Opus high, fresh): `docs/agents/qa-agent.md` | scenarios, bugs in the registry, `qa-report.md`, run evidence |
| 4 | UI/UX + Telegram parity | UX reviewer (Opus high, fresh): `docs/agents/ux-reviewer.md` | `ux-review.md`, approved baselines, bugs |
| 5 | Regression suite | runner | `regression`/`smoke` runs on the build |
| 6 | Release gate | coordinator: `tools/relay-release-gate.sh` | refusal with reasons, or `release-note-tested.md` |
| 7 | Device smoke → internal TestFlight | coordinator | smoke run on a test device (or release-config sim) |
| 8 | Android parity | same roles, emulator on Mojo | same evidence, `--platform android` |

The feature lead never writes the QA report or the UX review. QA and UX run in parallel on the same build.

**Tiers** (the coordinator picks; the gate checks the tier's evidence):

| Tier | When | Required |
|---|---|---|
| T0 hotfix | small fix, one area, no new surface | the bug's scenario red on the bad build and green on the fix, area + smoke + regression green, tree diff clean, unit. No spec, plan review or UX agent. Target: under 1 h after the build. |
| T1 change | changes to an existing feature | spec flow delta, QA on the area and «could break», UX on changed states, the above. |
| T2 new surface | new feature or screen | everything, incl. Fable plan review and one real-model run for bot-facing features. |

### 1. Spec with acceptance flows

`docs/templates/feature-spec.md`. Required: **Telegram reference** (per surface, the native screen and the component
class used), **acceptance flows** as `**AREA-F<n>.** person does X → sees Y → still true: Z` with the standard
invariants (create adds exactly one; close removes exactly that one; cancel/back changes nothing; survives relaunch)
and the edge-case checklist (0/1/many, back/close/cancel, interrupts, offline/slow, light/dark, Dynamic Type, RU/EN,
iPhone small/large, iPad, Duo, keyboard), **design source** per state, **things this could break**, **testability**
(an `accessibilityIdentifier` on every control, a localized label, the button trait) and **«Not tapped, because»**.
Example written for the dry run: `docs/relay-browser-tabs-spec.md`.

### 2. Implementation

`tools/relay_qa/unit.sh <worktree>` writes `evidence/<commit>/unit.json` and checks the working tree. Its Swift
package commands use `mojo-run`. Its Python and Docker commands run on the invoking host. Keep those on a worker.
On the coordination Mac, select only suites that dispatch all test work to the worker, for example
`tools/relay_qa/unit.sh "$PWD" --suites browserkit,homewidgetkit`. This subset alone cannot satisfy the release gate.

### 3. Black-box QA: the runner `tools/relay_qa/`

The machine that invokes `qa.py run` or `qa.py queue` executes the scenarios, processes the recordings and
writes evidence. Run them on a worker. For the one-phone measurements the coordinator on the mini handled
fixture requests over a private Rex connection. Mojo ran the scenarios, the device agent and OCR. The stock
`seed.py` expects local fixture access. Use the private fixture connection for worker runs and keep all
credentials on the coordinator. Forwarding only the device port still leaves the test process on the caller.

- `qa.py up` starts or refreshes the Mojo agent (restarts it when its source changed), the forward, and checks that
  mmdev 8065 and the fixtures 8895/8893 are shared to Mojo.
- Speed (2026-12-27). The agent reads the tree and hit tests through one `axe serve` process per simulator (AXe 2.3.0,
  `relay-qa/axe2`, put there by `qa.py up` from `axe2_local`): 0.4 s a tree instead of 1.6 s. **Touches go
  through AXe 2.x only with `--input-mode selected`; typing, keys, buttons, batches and swipes stay on 1.8.0** (2.x swipes
  move in finer steps and the app answers them differently). Any other 2.x
  input starts `axe hid-broker`, and the simulator then has no hardware keyboard until it is booted again: the soft
  keyboard comes up and Cmd-V (`paste`) does nothing. Screenshots stay on `simctl` (`axe screenshot` has other colours).
- A long-running simulator can take over four seconds just to receive a press from AXe 2.3. After two consecutive
  presses take at least two seconds beyond their hold time, or AXe reports `inputFailed`, future short taps on
  that lane use one contact in an AXe 1.8 batch. The failed press still fails the attempt. The runner never sends it
  again. The `spent` field separates `tap` and `tap+batch`. To compare routes, set `RELAY_QA_TAP_MODE=single`
  or `RELAY_QA_TAP_MODE=batch` for one run. The default is `auto`. Holds longer than 250 ms keep the single-press route.
- Waits. Every assertion, absence check, count, named shot and raw read keeps the old observation window
  (`Clock` in `device.py`). With IDB a following key, swipe, burst or launch waits for the specified settle and any
  explicit sleep. Reading server state adds no new delay. A toast is looked for at once after `q.at_once()`. Only the lookup
  of a control to tap may come sooner: it must be new on screen and stand still. Later looks after the same input do
  come sooner than before. Text the full picture does not give is read again from a crop or in strips.
- Text is recognized on the device's host (agent op `read`, `tools/relay-ocr.swift` with regions): only the words come
  over, not a 1-3 MB picture. `RELAY_QA_LOCAL_OCR` still reads on the runner's Mac, for when the host's Vision is wedged;
  not on the mini (it is for coordination only). Each result has `spent`: how often and how long every op ran.
- A second agent on another port (`RELAY_QA_AGENT_PORT`) leases each device on the shared 8871 agent too.
  Installation holds the same lease until extension registration finishes. Device operations renew a lease
  halfway through its lifetime, including polling during the long widget waits.
- `qa.py queue --lanes a,b,c [--suite smoke,regression,area:home-widgets] [--ipad all] [--plan]` runs a suite over
  several lanes from one queue (`lanes.py`, `fleet.py`): each scenario once on a phone and, if it is tagged `ipad`, once
  on an iPad, longest first. **A failure runs once more on another lane and both results are kept:** failed twice is
  FAIL, mixed is FLAKY. Exit 0 only when everything is a clean pass; `report.txt` lists the rest: FAIL, FLAKY, NOT-RUN
  (no lane could take it), PARTIAL (a part not covered) and warnings. The gate stays as strict as before: a flaky
  scenario blocks until a later run passes on the lane it failed on. A same-lane retry keeps separate pictures and
  trees under `attempt-2/`. Lanes must hold one build and have different people.
- Queue durations are estimates from the last eight passing timings per device kind. Set `RELAY_QA_HISTORY` to
  use a separate directory of runs. A scenario can supply `estimate_seconds` until it has measurements, and a
  separate `timing_id` when its wait policy changes. Old 30-minute widget waits inform the release run only.
- Lane health (`health.py`): text recognition reads a known picture, no iOS question over the app, Relay reaches its
  chat list, its person is online. Checked at the start, after each failure and every 10 scenarios; a lane that stays
  unfit after one repair is taken out and its work goes to the others. The failure before it still counts.
- The device host: a run starts or boots a simulator only at load < 10, ≥ 20 % memory free, < 20 GB of swap in use and
  < 5 MB/s going to swap, and waits otherwise (up to 90 min). Between scenarios the limits are load 24, 10 %, 25 MB/s and
  4 GB of swap growth since the start. One simulator boots at a time (a lock on the host). `RELAY_QA_START_LOAD`,
  `RELAY_QA_START_SWAP`, `RELAY_QA_MAX_LOAD`, `RELAY_QA_MAX_SIMS` (1: only while no other simulator is up) change them.
- `ipad` tag: the scenario depends on the iPad's layout. A suite runs only those on an iPad; `--ipad all` runs every one.
- `q.warn(text)`: passed, but must be read (Relay slow to connect after a launch). `q.not_covered(part, why)` /
  `q.covered(part)`: a part only some lanes can run (scoreboard's offline step needs a `net_port`). The gate refuses a
  scenario with a part that no passing result on the build covered. `"wants": ["net"]` sends it to such a lane.
- `q.unavailable(reason)` records NOT-RUN if the entire scenario lacks a prerequisite. This prevents a clean run.
  A development server with no cloud service for the account produces NOT-RUN for cloud-first. When it offers the
  service, the test still requires execution in the cloud. A task executed on the phone fails that check.
- `home-widgets/bot-updates` uses 60-s widget timelines (DEBUG remote `home op=timeline`, absent from release builds);
  `home-widgets/bot-updates-real` waits for iOS's own (70 min). Run it once per release on one phone via
  `--suite release` or its exact name. It is included in `all` and excluded from routine area runs.
  The foreground check starts its five-second timer before the update request. The two longer measurements
  record the first positive reading and repeat the content check. A reading after 30 minutes still shows the
  update, but leaves the timing requirement uncovered even if it is within the test's cleanup allowance.
- Account setup and temporary probes are excluded from area runs and `all`. Select them by name.
- Two consecutive phone scenarios can opt into `"start_at_chats": True`. After a clean scenario the next one
  uses the navigation setup command to return to Chats and checks the tab, drawer, menu, card and visible controls.
  An unconfirmed reset requires a fresh launch. First attempts on a new lane, retries, launch arguments and explicit
  seed steps keep their normal launch. Results include `warm_start`. Set `RELAY_QA_COLD_START=1` for a cold comparison.
- On a QA account without model access, `scripted_dm` enables a pair of scripted exchanges for CHAT-003.
  The first establishes a forum, the second checks that a flat reply clears it. This exercises the client
  without relying on a model response.
- Run the Python tests on the worker with
  `~/.local/bin/mojo-run -C "$PWD" --jobs 2 -- python3 -m unittest discover -s tools/relay_qa/tests`.
- `qa.py install --ipa X --commit C -d qa-1` archives the IPA by commit (`~/relay-builds/qa/ipa/`), copies it to Mojo
  and installs it keeping the login (whole-`.app` copy); records commit + SHA-256 on the device.
- `qa.py run [ids] --suite smoke|regression|area:<a>|all --matrix default|ux -d <dev>` runs scenarios, writes
  `~/relay-builds/qa/runs/<id>/` (results, log, a PNG and tree per named state, a screenshot on every failure) and
  `evidence/<commit>/runs/<id>.json`. A scenario fails on a new crash report, on no real input, or on no assertion.
- Interactive exploration: `qa.py tree|ocr|shot|tap|tap-id|tap-text|long-press|type|key|swipe|home|launch|url|
  appearance|lang|size|record|crashes -d <dev>`.
- Scenario API (`device.py`): `tap(id=…)`/`tap(label)`/`tap_text`, `type`/`paste`/`key`/`swipe`/`back`/`home`,
  `see`/`not_see`/`expect_count`, `inventory(prefix)` + `expect_delta`, `shot(state)`, `setup(...)` (debug remote,
  logged as SETUP), `L(en, ru)`. Lint at load: no `subprocess`, sockets or `relay-remote` in scenarios.
- Devices (`devices.json`, reused, never created per run): `qa-1` «Relay QA Pipeline iPhone» (iPhone 17 Pro, iOS 27,
  dave), `qa-small` (iPhone 17e), `android-1` (emulator `relay-api36`, port 5600). Runs pin the status bar to 9:41,
  turn off autocorrect, pre-grant photos/camera/mic (permission prompts are their own flows), keep the US hardware
  layout (Cyrillic goes through `paste`), and set the language and appearance per variant.
- `qa.py bug add|close|wontfix|list` — the one bug registry (`~/relay-builds/qa/bugs.json`), one severity scale
  (blocker/major/minor/polish), kinds func/ux/parity/a11y/crash/perf, `found_in`, `fixed_in`, scenario,
  `stage_should_have_caught`.
- `qa.py import-smoke report.json --commit C` turns a `tools/relay_qa_smoke.py` report (the checklist smoke from
  `relay/qa-fixes`) into run evidence, one result per checklist row; `docs/relay-qa-checklist.md` is the QA agent's
  exploration checklist for the browser.

#### Optional input helper for long runs on a portrait phone

On a long-lived simulator a new accessibility connection per gesture can exhaust the simulator's
`testmanagerd`. The lane can still read its existing AXe session while new connections fail. The optional
`RelayTouch.swift` helper keeps one input connection for the lease. The agent checks the current foreground
frame through its existing reader before each gesture. It sends taps, holds, bursts and swipes through the
FBSimulatorControl framework bundled with AXe 1.8. The swipe generator keeps its default step or an explicitly
requested fine step. An ambiguous delivery ends the attempt without repeating the gesture.

The helper is a host executable. It is absent from Relay and its extensions. On Mojo it needs the installed AXe
1.8 frameworks under `~/relay-builds/relay-qa/axe/bundled/Frameworks` and the matching headers from
[IDB at the AXe 1.8 revision](https://github.com/cameroncooke/idb/tree/604c51013438f0c3603b720a05a44b7c5b8f286d/PrivateHeaders).
Use a private destination for evaluation. This example assumes that checkout is at `~/relay-builds/idb-604c510`
on the worker.

```sh
~/.local/bin/mojo-run -C "$PWD" --jobs 5 -- /bin/bash -c '
  export IDB_CHECKOUT_DIR="$HOME/relay-builds/idb-604c510"
  exec "$HOME/.local/bin/tyto-agent" lease run build --task "Relay simulator input" --wait 120s -- \
    /bin/bash tools/relay_qa/build-touch.sh "$HOME/relay-builds/relay-qa/bin/relay-touch-test"
'
```

Set `RELAY_QA_TOUCH_TOOL` in the worker agent's environment to the executable's absolute path. With no override
the agent looks for `~/relay-builds/relay-qa/bin/relay-touch`. A missing executable keeps the AXe routes.
The helper needs a live simulator lease and AXe's persistent reader. The health reply includes `touch_tool`
and the run's `spent` field identifies actual helper calls as `tap+idb`, `swipe+idb` and `taps+idb`.
Check both the input timings and the observed results on known good and bad builds before changing a shared agent.

### 4. UI/UX review and Telegram parity

- `qa.py run --matrix ux`: small/light/EN, large/dark/RU, large/light/RU at AX-XL (plus iPad when the feature has it).
- `qa.py treediff <run>` (gating): each named state's accessibility tree versus the approved one (identifiers,
  control labels, frames ±2 pt); new and changed states must be reviewed; `--approve` records the baselines
  (PNGs content-addressed in `~/relay-builds/qa/baselines/`, one manifest per scenario in
  `tools/relay_qa/baselines/`).
- `qa.py pixdiff <run>` (advisory): baseline | current | highlighted diff, status bar and home indicator masked.
- `qa.py lint <run>`: candidates — tap targets < 44 pt, controls without a label, labelled elements without the button
  trait, English in a Russian UI and Cyrillic in English, controls under the status bar or off screen, truncation.
- `qa.py paritylint <base>`: `UIAlertController`, `UIMenu`/`UIAction`, `UIButton.Configuration`, system and hard-coded
  colours, `UIFont.systemFont`, raw `UIView.animate`, raw feedback generators, `UISheetPresentationController` in the
  changed Relay sources.
- The UX reviewer compares with the design source and with Telegram reference captures
  (`~/relay-builds/qa/telegram-reference/`), records motion (`qa.py record`), files findings with the major rubric
  (unreachable, covered, truncated primary text, wrong component, broken in dark/RU/AX, wrong behaviour versus
  Telegram, with a screenshot pair), and writes `ux-review.md` with a required «Telegram parity» table.

### 5. Regression suite

Every bug the owner or QA finds gets a scenario tagged `regression` and an entry in `tools/relay_qa/regressions.json`.
**A fix is accepted only when its scenario failed on the bad build and passes on the fix** (the gate checks both runs
in the evidence). Per commit: area + smoke + regression. One retry (`--retry`, marked); a flaky scenario may be
quarantined for at most 7 days (`regressions.json`, printed in the release note).

### 6. Release gate

```sh
tools/relay-release-gate.sh <branch|commit> --platform ios --tier T1 --spec docs/<feature>.md --area browser \
    [--base <last released commit>] [--carry-from <commit>] [--waive BUG-ID=reason] [--simulator-smoke-ok]
```

Refuses (exit 1, reasons listed) unless, for that commit, from `~/relay-builds/qa/evidence/<commit>/`:

- `unit.json` for this commit, all required suites run and green;
- runs on this commit's build: every `smoke` and `regression` scenario and every scenario of the release's areas
  (`--area`, plus the areas `--base..commit` touched per `areas.json`) passed with real input and an assertion **in
  every variant it ran in** (latest result per variant; results of an older version of a scenario file do not count);
  no crash in any run;
- T1/T2: every flow ID in `--spec` has a passing scenario; every identified control seen on the feature's surfaces was
  tapped by some scenario or is listed under «Not tapped, because»; `qa-report.md` and `ux-review.md` exist with this
  commit in their header and the UX review has a «Telegram parity» section;
- the registry: no open blocker/major found in an ancestor and not fixed in an ancestor (unless `--waive`d, printed);
  every fixed blocker/major has a scenario that failed on `found_in` and passes here; ≤ 10 open minors per area;
- tree diff: every named state of the passing runs was diffed clean or approved (all tiers);
- client builds: a smoke run on a test device, or `--simulator-smoke-ok` (printed);
- `--platform android`: refused until the Android gates are proven, unless `--allow-pending android`.

**Carry rule:** `--carry-from C0` reuses C0's QA/UX reports and flow runs only if C0 passed the gate itself (same
platform, same or higher tier) and is an ancestor; the areas touched since C0 must re-run on the new commit.

**Test scope (2026-12-21, owner: «не нужно каждый раз фул скоуп гонять», «скорость разработки тоже важна").** With
`--carry-from C0`, `regression`-tagged scenarios (and fixed bugs' scenarios fixed by C0) of areas the diff C0..C did
not touch count from their pass at C0 (or a pass C0 itself carried, while the scenario is unchanged); only smoke and
the touched areas' scenarios run on the new build. Fail-safe:
- the whole regression set re-runs for a changed file outside every `areas.json` glob, for shared app code
  (`SHARED_FULL`: non-Relay sources of `submodules/` and `Telegram/`, e.g. TelegramUI's AppDelegate, Display), and
  for the QA runner itself (qa.py, device.py…);
- a changed scenario helper (`scenarios/<dir>/_*.py`) touches every area whose scenarios import it; an area's code
  that others import touches them too (`DEPENDS`: browser → agent-control, otter, live-activity, home-widgets, hub);
- diffs ignore rename detection, so a file moved out of an area touches it;
- a regression scenario of no known area (strip, locale, smoke) always runs; an edited scenario is stale at C0; a
  failure on the new build is never covered by C0's pass; a scenario that crashed in any run on C0 is not carried. So keep `areas.json` accurate when adding code paths. Feature agents run
only their touched areas plus neighbours; the full matrix runs only when the carry can't apply (no passed ancestor,
unmapped files) or for a reset. A refused re-run of a commit that already passed writes `gate-refused.json` and leaves
the pass in `gate.json`; each pass is also kept per platform in `gate-<platform>.json` (the record carry reads), with
the scenarios it carried, so later releases can still carry from it.

The gate reads the spec from the gated commit (falling back to the QA checkout's copy, printed), and the scenarios and
regression list from the checkout it runs in: run it from the pipeline checkout (`relay/pipeline`, to be merged into
`relay/agent-browser` so every branch carries it). A runner leases a simulator for the whole run and discards the run
if the installed build changes under it.

On success it writes `release-note-tested.md` («Что проверено»: suites, scenarios and devices, flows, coverage,
bugs fixed and pinned, open minors, waivers, quarantines) and `gate.json`.

### 7. Device smoke before the owner

The smoke suite on a test device before anyone's phone. The iPhone 8 «Meoi» (iOS 16.7.7, jailbroken, phone-control
skill) is a canary for release signing, launch, real push, slow hardware and the smallest screen — only once its UDID
is in the development profile and the build supports iOS 16; it says nothing about the Dynamic Island, glass or iOS 27
touches, so the release-configuration iOS 27 simulator smoke is always run too. The owner's phone only with his OK.
Then internal TestFlight, with `release-note-tested.md` in the note.

### 8. Android parity

Same stages on the emulator on Mojo: `mojo_agent.py` has an adb backend (uiautomator tree in dp, input tap/swipe/text,
keyevents, screencap, Vision OCR, `adb reverse` for 8065/8895/8893, permissions, locale, night mode). Proven in the
dry run (`scenarios/android/chat_list_launch.py` green on `android-1`). Telegram Android draws chat rows itself, so
they are not in the uiautomator tree: use `tap_text` there. Pending: an Android scenario set per feature and the APK
install by commit (`qa.py install --ipa <apk>` works through `adb install -r`).

## How the coordinator uses it

1. New feature: the lead writes the spec from the template (T2: Fable reviews the plan), implements, runs `unit.sh`,
   gets one code review.
2. Build the sim IPA once per commit; spawn the QA agent and the UX reviewer with their prompts (fill the `{…}`).
3. Bugs go back to the lead; each fix lands with its scenario red→green; the QA agent closes the bug in the registry.
4. `tools/relay-release-gate.sh relay/<branch> …`; when it refuses, the reasons say exactly what is missing.
5. Device smoke → internal TestFlight → owner, with «Что проверено» from the gate in the note.

Owner-found bugs are filed with `--found-by owner --stage <the stage that should have caught it>`, and that stage's
checklist or template gets the missing line.

## Review and decisions (Fable, high effort, 2026-12-14)

The review's verdict: right direction, but as written it would not reliably have caught «+» (spec 3.1 says only "«+»
(new start page)": a fresh QA agent taps «+», sees a start page and passes), and the gate could be satisfied by prose.
Decisions, each now part of the pipeline above and below:

1. **Flows carry post-conditions.** `F<n>. person does X → sees Y → still true: Z`. Standard invariants every flow
   inherits unless it says otherwise: *create adds exactly one; close removes exactly that one; cancel/back changes
   nothing; the state survives a relaunch*. The runner's `q.inventory()` snapshots what is on screen (identified
   controls and their labels) so a scenario asserts the delta, not just the new screen. The plan reviewer checks the
   post-conditions.
2. **Control coverage.** The runner records every identified control (`accessibilityIdentifier`) seen on the
   feature's surfaces and which ones were really tapped. An untapped control fails the gate unless the spec lists it
   under «Not tapped, because». «Nobody tapped «+»» cannot recur silently.
3. **The gate reads only runner-written JSON**: per-run results (commit, IPA SHA, device, variant, per-flow real-input
   count, assertions, setup calls, screenshot hashes, crashes, coverage), `unit.json`, and the structured bug registry
   (`qa.py bug …`). Flow IDs are parsed from the spec; each needs a passing run with ≥1 real input and ≥1 assertion.
   `qa-report.md` and `ux-review.md` must exist (narrative), but cannot pass the gate on their own.
4. **Carry rule bound to the diff.** Evidence can be carried only from an ancestor commit that passed the gate's
   checks itself; the changed paths since then map to areas (`tools/relay_qa/areas.json`), whose scenarios (plus
   smoke) must pass again on the new commit. Evidence records the server-plugin and Hermes versions it ran against.
5. **UX major rubric.** A UX finding is a major only with an objective class: unreachable, covered, truncated primary
   text, wrong component (not Telegram's), broken in dark or RU or at AX sizes, wrong behaviour versus Telegram, and a
   screenshot (pair). Otherwise minor. Majors block; one review round plus one re-check; waivers are printed.
6. **Tiers** — the coordinator picks, the gate checks the tier's evidence:

   | Tier | When | Required |
   |---|---|---|
   | T0 hotfix | small fix, one area, no new surface | the bug's scenario red on the bad build and green on the fix, area + smoke scenarios, tree diff clean, unit. No spec, plan review or UX agent. Target: under 1 h after the build. |
   | T1 change | changes to an existing feature | flow delta in the spec, QA on the area + «could break», UX on the changed states, area regression. |
   | T2 new surface | new feature or screen | everything above. |
7. **Automatic failures.** A new crash report of the app, or an assertion, fails the scenario that was running.
8. **Visual baselines are advisory; the accessibility-tree diff is the gate.** A 0.5 % pixel threshold misses a
   missing icon and trips on timestamps, avatars and web pages. The gate compares the tree of each named state
   (identifier set, labels, frames within ±2 pt) with the approved one; pixel diffs (with masks) are a triage aid for
   the UX reviewer. Baselines live outside git, content-addressed, with one small manifest per scenario in git.
9. **Matrix reduced to three configurations**: small/light/EN, large/dark/RU, and AX-XL/RU (plus iPad when the
   feature exists there).
10. **Telegram parity made checkable**: a reference library of ~20 native components captured once per base build
    (ItemList settings, ContextController, ActionSheet, TextAlert, UndoOverlay, search, tab bar, sheets, Telegram's
    own browser and its tabs); the spec's Telegram-reference table names the class each surface uses; a static parity
    lint over changed Relay sources (`UIAlertController`, `UIMenu`, `UIButton.Configuration`, system colours,
    `UIFont.systemFont`, raw `UIView.animate`, direct feedback generators); motion from screen recordings cut into
    frame strips beside the reference; haptics by the code's use of Telegram's `HapticFeedback`.
11. **Regression suite cost.** Per commit: area + smoke. Before TestFlight: the whole suite. One retry; a flaky
    scenario can be quarantined for 7 days (printed in the note), not skipped silently.
12. **Other additions**: seed smoke from `docs/release/REGRESSION.md` (●); IPAs archived by commit
    (`~/relay-builds/qa/ipa/<commit>.ipa`); every owner-found bug is tagged with the stage that should have caught
    it, and that stage's checklist is updated; a cap on open minors per area (10); an upgrade-from-last-TestFlight
    scenario and a two-account scenario in the full suite; one real-model run at T2 for bot-facing features.
13. **Pipeline acceptance test.** Give a fresh QA agent a known-bad build and the original spec and measure how many
    of the owner's bugs it finds. The dry run below does this on the browser.

Answers: (1) outside git, content-addressed, per-scenario manifests; (2) only with the diff-bound carry rule; (3) yes,
with the rubric; (4) Python files restricted to the scenario API, with a declared flow ID, lint forbids `subprocess`
and the debug remote outside `q.setup`; (5) the iPhone 8 is a canary for release signing, launch, real push, slow
hardware and the smallest screen — it says nothing about the Dynamic Island, glass or iOS 27 touches, so the
release-configuration iOS 27 simulator smoke stays mandatory.

## Dry run (2026-12-14)

Feature: the browser tab overview and start page (browser v3), spec `docs/relay-browser-tabs-spec.md`.

**Known-bad `57cfdba86c`** (the released build with the owner's «+» bug), built from source by
`~/Developer/relay-calls-integration/build-pipeline-sim.sh`, installed on `qa-1` and `qa-small` by commit.

- Unit suites green (RelayBrowserKit 68/68 on Mojo, Hermes plugin 572 tests, Go plugin): **they cannot see the bug**.
- `browser/tab-plus-new-tab` (real taps: Apps → Browser → address → ⧉ → «+» → ⧉) **fails in all four variants**
  (light RU; small light EN; dark RU; AX-XL RU): `relay-tab-card-yours 1 -> 1 (expected +1)`; the screenshot shows
  only «Новая вкладка». `browser/tab-close-one` cannot even make two tabs.
- Gate: `tools/relay-release-gate.sh 57cfdba86c --tier T1 --spec docs/relay-browser-tabs-spec.md --area browser`
  → **REFUSED, 17 reasons** (smoke/regression/area red, flows TABS-F2/F3 unproven, ✕ never tapped, 1 open blocker +
  4 open majors, no UX review, tree diff, device smoke). Evidence: `~/relay-builds/qa/evidence/57cfdba86c…/`.
- Found by the runner while building it (now in the registry): the browser bar's buttons are unlabelled Groups for
  VoiceOver and «Back» stays English in RU (BROW-011); the Apps drawer is English in a Russian UI (HUB-001) and
  invisible to VoiceOver (HUB-002); Relay strings follow iOS while Telegram's follow its in-app language, so screens
  mix languages (CHAT-001); a scheme-less `IP:port/path` in the bar does nothing (BROW-007, also found by the
  browser QA agent as B7); a photo-library prompt at launch (CHAT-002); the Hub hint is a 20 pt target (HUB-003).
- UX reviewer (fresh Opus with `docs/agents/ux-reviewer.md`, blind on the matrix run): verdict fail; new majors
  BROW-012 (long-press is `UIMenu`, not Telegram's `ContextController`), BROW-013 (no Dynamic Type: identical at
  AX-XL while Telegram's own rows grow), BROW-014 (VoiceOver reaches the chat list behind the browser); 13 ✗ in the
  parity table; `qa.py paritylint --all`: 421 parity candidates across Relay modules (149 `UIMenu`/`UIAction`,
  95 hard-coded colours, 56 raw animations, 35 system fonts).
- The three running QA agents (browser, hub, chat) use three different severity scales; the registry now has one.

**Fixed `8784dc0b56`** (`relay/qa-fixes`, the browser QA agent's fixes), built the same way.

- Unit suites green (RelayBrowserKit 80/80). All 8 iOS scenarios pass with real taps (`«+»` 1 → 2 tabs and the earlier
  page opens; `✕` 2 → 1 and the other tab stays; `Готово` changes nothing; a scheme-less local address opens); the
  UX matrix passes 15/15. Regression scenarios red on 57cfdba86c and green here: BROW-001, BROW-007, BROW-008.
- `tools/relay_qa_smoke.py` (the checklist smoke from relay/qa-fixes) re-run on this exact build on `qa-1` and
  imported: 16/19; S1 and T1 fail on account data (the tool expects carol's hub sections, the QA phone is dave),
  N6 filed for investigation (BROW-022).
- UX re-check (fresh Opus): «+» fixed in all variants; still open: BROW-011 (bar buttons not buttons for VoiceOver,
  «Back» in English), BROW-012 (`UIMenu`), BROW-013 (no Dynamic Type), BROW-014 (VoiceOver behind the overview: the
  fix's `accessibilityViewIsModal` sits on a nested view; confirm on a device); new major BROW-020 (Russian card
  titles cut to «Новая вкл…»); parity ✗ 13 → 12; 41 tree baselines approved.
- Gate strict: **REFUSED, 7 reasons** (the five open majors, BROW-010 fixed without a runnable scenario, no device
  smoke). With six printed waivers and `--simulator-smoke-ok`: **PASSED**, `release-note-tested.md` written. My
  recommendation is not to waive BROW-020 and BROW-011: both are cheap T0 fixes and exactly the "obvious" kind.
- Pages: `~/prototypes/relay-qa-pipeline/index.html` (127.0.0.1:8970; tailnet path `/relay-qa-pipeline`, unreachable
  while the tailnet HTTPS certificate is broken).

**What the dry run taught the pipeline** (already folded in): crash reports on Mojo are shared by every simulator
(filter by UDID — a chat-QA crash was first blamed on our scenario); the accessibility tree lists covered elements
(use identifiers and OCR); typing needs the US layout and a focus wait, Cyrillic goes through paste; autocorrect off;
permission prompts pre-granted; long-press needs a separate touch-down/up; Mojo's Command Line Tools lost the
swift-testing macro plugin (unit.sh uses Xcode); a fresh reviewer agent with the prompt found real parity/a11y
majors the feature agents never reported.
