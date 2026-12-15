# Relay browser speed (agent browser-use)

2026-12-14. Android PR #1 (Vladimir, "Cache unchanged WebView snapshots") reviewed with measurements, the agent's step
loop profiled end to end, and the biggest wins implemented on Android (`relay-agent-browser`) and iOS
(`relay/browser-speed`). Mirrored in both repos (`docs/relay-browser-speed.md`).

## 1. Where a step's time goes

From the dev bot's logs and transcripts (`relaybrowser` profile, Dec 2–14: 2 700 browser tool calls, 8 650 model calls,
1 089 browser turns):

| Part of a step | Median | Notes |
|---|---|---|
| Model call (gpt-6.2-sol, ~40k prompt, 99 % cached, 30–140 output tokens) | **2.8 s** (p90 8.1 s) | Time to first token dominates; output is short. |
| `snapshot` tool, whole round trip (Hermes → plugin → device → result) | 0.09 s | Transport (long-poll, WebSocket push, claim, result POST) is well under 0.1 s: not worth changing. |
| `click` | 0.6 s | Mostly the settle wait (≥ 350 ms quiet). |
| `open` | 1.8 s (23 % over 4 s) | The load event: pictures, ads and trackers. |
| Observation | ~1 000 chars | ~300 tokens on a 40k cached prompt: not a lever. |

So the model's round trips are ~80 % of a task, and the levers are **fewer model round trips** and **shorter waits for
slow pages**; the device-side JavaScript matters only on long pages, mostly on iOS.

Wasted model round trips found in the transcripts (each costs ~3 s):

- 19 % of all steps in browser turns are only `skill_view` / `tool_describe` / `tool_search`; 9.5 % are only
  `tool_describe`: the browser tools are deferred behind Hermes' tool search, so the model describes them before use.
- 139 `click → snapshot` and 87 `open → snapshot` pairs: a read right after an action whose result already is the page
  after it. The skill told it to ("After a click that navigates … read again"), and so did the tool guidance.
- 81 `snapshot → no_browser`: a read before anything was opened.

## 2. The PR measured

Bench: Relay's page scripts injected into real and fixture pages in headless Chromium (Android's scripts) and WebKit
(iOS's scripts) on Mojo (Playwright, project-local in `~/relay-builds/speed-bench`), mobile viewport, one simulated
agent step per load: the executor's look before, the agent's observation, three repeat reads 1.5 s apart, a scroll and
two more reads. Pages: the six `relay-browser-v2-fixtures`, and live profi.ru, plati.market, zapis.mfa.gov.by, habr,
a long Wikipedia article, wildberries; dns-shop and ozon answered their bot walls to a headless client (no evasion), so
only their wall pages were measured. Times are desktop-class CPU; a phone is several times slower.

| Page | Nodes | CSS rules | Walk, Android JS (ms) | Walk, iOS JS (ms) | PR cache hits on repeat reads | PR state check (ms) |
|---|---|---|---|---|---|---|
| Fixtures (6) | 7–186 | 1–18 | 0.2–2.4 | 0–3 | **54/54** | 0–0.3 |
| zapis.mfa.gov.by | 69 | 712 | 1–3 | 1–3 | 0/6 | 0.3 |
| profi.ru | 3 700 | 4 900 | 11–21 | 19–47 | 0/6 | 0.05 |
| plati.market | 5 300 | 2 800 | 12–19 | 25–44 | 0/6 | 0 |
| habr.com | 2 100 | 2 500 + 43 cross-origin | 9–19 | 14–23 | 0/6 | 0 |
| Wikipedia (long article) | 12 200 | 1 900 | 42–53 | **450–470** | 0/6 | 0 |
| dns-shop / ozon (bot walls) | 19–29 | 0–7 | 0.1–3 | 0–6 | 6/6, 0/6 | 0.1 |

Concerns checked:

- (a) Cost on every action: the state check gives up early on real pages (0–0.3 ms), so it costs nothing there; on
  fixtures it doubles a 0.5 ms walk. Not a problem.
- (b) Hit rate: **zero on every real page**. The state hash refuses more than 120 CSS rules (real pages have
  700–5 000), cross-origin style sheets, running animations, iframes, canvases, over 2 000 elements and incomplete
  images. It hits only on tiny pages, where a walk costs about 1 ms.
- (c) Correctness: a second, separate change detector (its own MutationObserver, ~20 event listeners in the page's
  world, a hash of input values and scroll offsets) that misses closed shadow roots and CSSOM-only changes. Risk for
  no measured benefit.

The other half of the PR — the executor no longer walks the page before a `snapshot` (it has no receipt) — saves a
whole walk per read (10–50 ms Android JS, up to 470 ms iOS JS on long pages).

## 3. Decision

PR #1 is merged into `relay-agent-browser` with Vladimir's commit kept as is (`05f65b0e2`), followed by
`eeb11f8c6`, which removes the snapshot cache and its `reuse` option and keeps and extends the executor change.

## 4. What changed (both platforms unless noted)

1. **No look before a read.** `snapshot`, `status`, `screenshot`, `extract` (and `hand_over` on iOS) skip the
   executor's pre-action walk: none has a receipt. (Android `hand_over` keeps it: it rings an element of it.)
2. **Reuse the agent's last look.** Each viewport observation carries a page mark taken in the same call
   (`NS.pageMark`: document id, Gepetto's DOM change count, the person's own input count, scroll, viewport, zoom and
   its offset, URL; 0.01 ms). An action whose
   page mark is unchanged takes that observation as its look before instead of walking again. Real pages were DOM-quiet
   for > 5 s between steps on 5 of 8 sites; habr, plati and wildberries change every 1–2 s and are walked as before.
   Limit: changes inside shadow roots and frames are not in the count (the receipt is a hint; the observation after
   the action is always fresh).
3. **One round trip per page call (iOS).** `AgentPage.call` asked whether the scripts were installed, then called:
   two `evaluateJavaScript` round trips per call, ~10 calls per click. Now the call answers a sentinel when they are
   missing (Android already worked this way).
4. **Settle without overshoot.** The settle wait polled every 120 ms; now the page says how long until its quiet window
   closes (`NS.settleLeft`) and the wait sleeps that long (15–120 ms). Same rule (loaded, 350 ms quiet).
5. **Slow loads end when the page is usable.** `open`, `back`, `forward` and `reload` waited for the load event (up to
   25 s), then settled. After 3 s, a load now ends once its **new** document (`NS.loadState` id differs from the page
   before) has finished DOMContentLoaded and is DOM-quiet for 1 s; pictures and trackers keep loading. Those looks at
   a loading page are probes (2 s, never "frozen"). Loads under 3 s are unchanged; a wait
   that cannot tell the documents apart waits as before.

   | Page (cold cache, Mojo) | Load event | Parsed + quiet 1 s |
   |---|---|---|
   | habr.com, Chromium / WebKit | 7.6–11.1 s / 8.9–9.0 s | 2.6–3.1 s / 3.0–3.4 s |
   | Wikipedia article | 5.1–7.1 s / 5.2–10.1 s | 2.2–2.6 s / 4.0–5.9 s |
   | profi.ru, WebKit | > 45 s (open's 25 s cap) | 3.0–3.1 s |
   | zapis.mfa.gov.by | 0.4–0.7 s | (unchanged: under 3 s) |

6. **Fewer model round trips (Hermes `relay_browser` 0.26.1).** The tool guidance and the skill now say that an
   action's result already is the page after it (no snapshot after an action), and that a site is started with `open`
   (a read with no page answers `no_browser`). The per-turn Relay hint lists every browser tool's arguments
   (`client_browser_click {index}` …), so the model calls them through `tool_call` without a `tool_describe` round trip
   first; it still reads `client_browser_open`'s rules once per conversation.

## 5. Real-model before / after (dev bot, iOS simulator on Mojo)

`relaybrowser` (gpt-6.2-sol) on mmdev, user `speedtest` on a dedicated clone simulator, fresh session per run
(`/new`). Before: app `57cfdba86c` + plugin 0.26.0; after: app `14af0cb17b` + plugin 0.26.1. Tasks: add the cheapest
RTX 5070 to the cart on the DNS stand-in (`dns.html`, served on Mojo), and find the launch price of Apple Vision Pro
through ru.wikipedia.org's own search. All runs answered correctly.

| Task | Before: turn time (s) | After: turn time (s) | Model calls before → after | `tool_describe` calls | Model time (s) | Tool time (s) |
|---|---|---|---|---|---|---|
| DNS stand-in, add to cart | 44.6, 42.7, 40.5 (**42.6**) | 31.6, 37.6, 27.8 (**32.3**, −24 %) | 10.7 → 7.0 | 7 → 0 | 37.7 → 27.9 | 4.3 → 3.9 |
| ru.wikipedia.org search | 38.6, 38.6, 51.5 (**42.9**) | 37.2, 44.1, 41.9 (**41.1**, −4 %) | 9.7 → 8.3 | 3 → 0 | 35.7 → 34.4 | 6.7 → 6.0 |

The win is the model round trips (`tool_describe` gone; model time per call is unchanged, 2.2–6.7 s). The Wikipedia
difference is within the run-to-run spread of one real site and one real model. The page kept its cart between runs, so
runs 2–3 of each series found the card already added; both series ran in the same state. The device's own time is
small on these short pages and fast loads (no `open` here took over 3 s); the slow-load and walk savings show on heavy
pages (§2, §4.5).

## 6. Review

One independent review (Opus). Fixed before commit: a read of a stuck page answered ok with an empty page on iOS (the
look before used to catch it; the observation now does); a slow load could end on an app shell before its deferred
scripts ran (now it needs DOMContentLoaded to have finished); the looks at a loading page on iOS could mark it frozen
(they are probes: 2 s, never frozen); the page mark is now taken in the same call as the walk, counts the person's own
input and the visual viewport's offset, and `eval` drops it; the slow-load test now really keeps the page being left in
place.

## 7. Not done, next

- The iOS walk itself is slow on long pages (470 ms in desktop WebKit on a 12 000-node article, the 1.5 s budget on a
  phone); with points 1–2 it now runs about once per step instead of twice. Making `PageScriptObserve` cheaper (cache
  computed styles across the probes, skip off-screen subtrees early) is the next device-side win.
- `skill_view` is still a model round trip at the start of most conversations (Hermes' progressive skill loading).
- Android: the action after a slow `open` still waits for the load event in its settle (up to 8 s); iOS the same.
  Telling a provisional navigation from subresource loading needs the navigation delegate.
- Results do not say that the page is still loading (after an early end of a slow load, or a navigation that outlasts
  the 8 s settle): a `loading` flag in the result would tell the model when a second read is worth it.
- The browser-tools line costs ~250 tokens on every Relay turn, browser task or not (cached with the prompt).
