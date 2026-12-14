# <Feature>: <one line, what the person gets> (spec, YYYY-MM-DD)

Tier: T0 hotfix / T1 change / **T2 new surface** (docs/relay-pipeline.md). Area(s): `browser` (tools/relay_qa/areas.json).
Branch: `relay/<name>`. Lead: <agent>. Plan reviewer: Fable (T2) or none (T0/T1).

## The ask

The owner's words (verbatim, Russian if he wrote Russian), and what problem it solves.

## Design source

Per state: the mockup or lab screen the UX reviewer compares against (`~/prototypes/<lab>/screens/png/<id>.png`). A
state without a mockup says «no mockup: follows <Telegram screen>».

## Telegram reference

Every new or changed surface mirrors a native Telegram screen or component. Name the class the code will use, and
what must match. «Custom» needs a reason. (Standard: `~/relay-builds/qa/TELEGRAM-PARITY.md`.)

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| Tab overview | Telegram's minimized browsers sheet | `ViewController` on the root + `ComponentView`s | grid metrics, close ✕ hit area, spring on appear/dismiss, haptic on close |
| Card long-press | Chat list long-press | `ContextController` with preview | not `UIMenu` |
| Confirm stop | «Delete chat?» alert | `textAlertController` | destructive red, Cancel bold |

## Acceptance flows

The QA agent's script. Each flow: an ID, the person's action, what they see, and what must **still be true** after
(the post-condition). Standard invariants apply to every flow unless it says otherwise:

- **create adds exactly one** (a tab, a message, a card) and nothing else changes;
- **close/delete removes exactly that one**;
- **cancel / back / swipe-dismiss changes nothing**;
- **the state survives a relaunch** (or the spec says it does not, and why).

Write them so they can be checked by looking at the screen:

**AREA-F1.** Person opens Apps → Browser → sees the start page with «Сейчас идёт», «Избранное», … → still true: no
keyboard raised, the bottom bar shows «Поиск или адрес».

**AREA-F2.** Person has a page open → taps ⧉ → taps «+» → sees a new start page → still true: ⧉ lists one more tab
than before; the earlier page is listed and opens where it was.

Edge cases (list the ones that apply, each as its own flow or as a line under a flow):

- 0 / 1 / many items (empty states; one item; more than fit on screen; long titles in RU);
- back, close, cancel, swipe-dismiss, double tap, tapping twice fast, tapping during an animation;
- interrupt: home and back, lock, incoming call, notification banner tap, rotation, app killed and relaunched;
- offline, slow network (`qa.py net slow` when available), server error;
- light / dark; Dynamic Type default and AX-XL; RU / EN (and the RU tone: Telegram's capitalisation, «вы»);
- iPhone small (17e) and large (Pro Max), iPad (split view), iPhone Duo (layout changes only);
- keyboard: a field is never covered, return key does the obvious thing, keyboard dismisses on scroll/tap out;
- accessibility: every control has a VoiceOver label and the button trait; tap targets ≥ 44 pt.

## Things this could break

The neighbours whose scenarios must re-run (areas and named flows), e.g. for a browser change: chat links opening in
the browser, mini apps, Instant View, Telegram's minimized browsers strip, the island, background tabs, Live Activity.

## Testability

- Every control a flow touches has an `accessibilityIdentifier` (`relay-<surface>-<control>`) and a localized
  `accessibilityLabel`. Containers that hold cards have identifiers too (the runner counts cards by identifier).
- Debug-remote commands needed for **setup only** (seeding an agent task, a background tab).

### Not tapped, because

Identifiers on the feature's screens that no scenario taps, each with the reason (the gate refuses untapped controls
that are not listed here). Example: `relay-tab-card-close-agent` — stopping a real agent task needs the dev bot (run
in the real-model T2 pass instead).

## Design

(The implementation plan, as before: data, code map, phases, risks.)

## Tests

- Unit/contract: which suites, what they pin (`tools/relay_qa/unit.sh` runs them).
- Scenarios: `tools/relay_qa/scenarios/<area>/…` written by the QA agent from the flows above.

## Review and decisions

(The plan reviewer's findings and what changed.)
