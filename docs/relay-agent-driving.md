# Relay Agent Browser: driving real websites

Status (2026-12-03): design, eval before the change, and the review. Branch `relay/agent-driving` (from
`relay/agent-browser` f3ada8a995). This builds on `docs/relay-agent-browser.md` (the contract, the page script, the
tools) and `docs/relay-agent-offscreen.md` (the staged page). Nothing here changes the protocol: one command is
added (`tap_at`), one gets an optional argument (`type` without `index`), and the page script still runs only in
the isolated content world.

The owner asked Vitalik (production, the default Hermes profile) to add a person in App Store Connect › Users and
Access › People. The bot drove Relay's offscreen browser, could not tap the blue **+**, handed the page over just for
that tap, and said: "the + button is visible on screen, but Relay's browser doesn't expose it as an element I can
click". The owner: "Do it yourself. Why can't you?" and then:

> The browser use skill is not perfect. I think we should reconsider the approach. Do extensive testing on different
> websites and maybe borrow some ideas from page-agent (alibaba).

## Diagnosis: the App Store Connect "+"

Evidence: the production session (Hermes `state.db`, session `20261203_195551_73b57568`, read only). On
`https://appstoreconnect.apple.com/access/users` (20:06:19 to 20:06:52) every observation was:

```
ELEMENTS (10):
[0]<link href="/">App Store Connect</link>
[1]<link href="/access/users">People</link>
[2]<clickable>People</clickable>
[3]<clickable>Users and Access</clickable>
[4]<button>All</button>
[5]<button>Edit</button>
[6]<button>Search</button>
[7]<button>All Apps</button>
[8]<link href="/access/users/…/settings">(the account's e-mail)</link>
[9]<button>All Apps</button>
VISIBLE TEXT: … Users and Access People People Sandbox Integrations Xcode Cloud All All Apps Edit …
```

The bot took an annotated screenshot, saw the "+" without a number, and handed over. What the evidence shows:

1. **The "+" has no text at all** (the visible text has no "+", "Add" or "New"), so whatever element it is, it is an
   icon-only control. ASC is React with styled-components (`@maison/*` micro-apps from `unpkg.apple.com`; their UI kit
   renders `Box as="button"`, `role="button" tabIndex="0"` icon controls and opacity-0 inputs over styled boxes).
2. **It was not listed at all**, not even as an unnamed `<button></button>`. On another ASC page in the same session
   the driver did list an unnamed `[3]<button></button>`, so a plain, uncovered `<button>` would have appeared. The
   "+" therefore fell into one of the driver's drop paths, all of which return nothing to the model:
   - **cursor inheritance** (`PageScript.isInteractive`): an element with `cursor: pointer` is listed only if its
     parent does not also have it. An icon inside a clickable title row (the "People" heading is itself listed as
     `[2]<clickable>People</clickable>`) is folded into the row, and the row's tap point is its centre, on the word
     "People", not on the "+";
   - **no cursor and no role**: a React `onClick` on a `div`/`span` with no `cursor: pointer` is invisible to an
     isolated-world script (listeners and React props are page-world state);
   - **the centre hit test** (`PageScript.isCovered`): one probe at the centre of the element's first box; an icon
     whose centre is under another element, or clipped by an `overflow` ancestor, is dropped as "covered";
   - **`aria-hidden="true"`** on the control itself (dropped by `snapshot`);
   - **opacity 0** (`isVisible`): the kit's invisible-input-over-a-styled-box pattern.
   We cannot sign in to ASC, so which of these it was is not proven; `fixtures/asc-people.html` reproduces each one on
   an ASC-like People header, and the eval shows the before driver misses all of them (below). The first is the best
   fit for the trace (`[2]<clickable>People</clickable>` on the heading next to the "+").
3. **A second defect in the same session:** on the New User form (20:07:55) the role checkboxes Developer, App
   Manager, Customer Support, Marketing and the Next button were missing **even from a full snapshot** (`full: true`)
   until the bot scrolled the panel. Elements inside a scrolling container but outside its visible part are dropped
   by the same centre hit test (the hit is the container, an ancestor, read as "clipped"), so the model never learns
   they exist. The fixture's role panel (cases L5, L6) reproduces it.
4. **The hand-over itself** came from guidance: `hand_over` says "or a popup you cannot get past", and nothing told
   the bot what to do when it can see a control that has no index. It had a screenshot and no way to act on it.

The fix therefore has three parts: list what a finger can reach (detection), name icon controls (labels), and give
the bot a way to act on what it sees when there is still no index (a coordinate tap), with guidance that a missing
element is never a reason to hand over.

## Eval

`tools/relay-agent-driving-eval/` (run with `run.sh`, details in its README section below).

**The browser.** A macOS `WKWebView` at 390×844 with an iPhone Safari user agent, on screen behind other windows so
WebKit does not throttle it. It runs the app's own page script, extracted from the Swift sources
(`extract_js.py`, from the working tree or any revision), in an isolated `WKContentWorld` as `AgentPage` does, and
calls `snapshot` with the options `AgentPage.observe(forAgent: true)` uses. Several driver versions run on **the same
loaded page**, each in its own world, so before/after is never confounded by a site changing between runs (ads,
A/B tests, bot walls). The model's text is rendered by each version's own `PageSnapshot.swift` (`render-main.swift`).

**The reference.** A page-world script the app never runs (`gt-hook.js`, `gt-collect.js`): a document-start hook on
`EventTarget.prototype.addEventListener` records elements given click / pointer / touch listeners (vanilla, Lit, Vue,
Angular through zone.js, Svelte), plus React props (`__reactProps$*.onClick` and friends), Vue 3 invokers, jQuery data
events, inline `on*` handlers, native controls and ARIA widget roles. A **target** is such an element that is visible,
in the viewport, not a page-sized container, and that a finger reaches: one of five probe points (centre and four
inner points) hits it or its descendant. Targets with nearly the same box (IoU ≥ 0.85) count once. The reference
cannot see delegated listeners (jQuery `.on(selector)`) or canvas-drawn controls; it is an independent signal, not
the truth, and it is deliberately not the driver's own heuristics.

**Scoring** (`score.py`): a listed element covers a target when it is the target, inside it or around it, and the
driver's tap point (the listed element's centre) lands in the target's box (a card listed for the button in its
corner does not count). Only the first 60 elements count: that is what the model reads.

| Metric | Meaning |
| --- | --- |
| recall | targets covered / targets (micro over all targets, macro = mean of per-site recall) |
| custom recall | the same for targets with no native or ARIA signal (handlers on divs and spans): where the misses are |
| icon-only found / named | targets with no text: covered, and covered with a non-empty name |
| named when the page names it | icon-only targets whose markup carries a name (aria-label, labelledby, title, SVG title, img alt) and that are covered with a name |
| unnamed per page | listed elements the model reads as `<button></button>` |
| unsupported | listed elements with no reference signal on them, 3 ancestors or descendants (noise) |
| tokens | characters of the rendered observation / 4 |
| ms | the snapshot call, median |

**Corpus** (`corpus.json`, 81 entries): Apple's public developer and store pages and the ASC sign-in; big sites
(GitHub, Wikipedia, YouTube, Amazon, Stack Overflow, Reddit, Hacker News, BBC, eBay, DuckDuckGo, Notion help, Target,
Walmart, Nike, Coursera); booking and search forms (Booking, Airbnb, Google Flights, Tripadvisor, Craigslist, Google
Translate); maps and canvas apps (Google Maps, OpenStreetMap, Excalidraw, diagrams.net, Photopea); SPAs (TodoMVC,
Conduit, react-admin, Linear, Vercel, Spotify, Trello, Twitch, Duolingo, the MUI dashboard, shadcn tasks); component
libraries (MUI, Ant Design, shadcn/Radix, react-window; shadow DOM: Shoelace, Material Web, Spectrum, Ionic; vanilla:
WAI-ARIA APG, flatpickr, Choices, a w3schools iframe); **open states**, where the eval taps a trigger in the page
world first (MUI autocomplete and date picker, Radix and shadcn menus and pickers, Shoelace and Ant Design selects,
flatpickr, Choices, the APG combobox, a Trello card); and the ASC fixture. Some sites answer this Mac with a bot wall
(IMDb 403, Kayak captcha, npm and Reddit challenges, Google's consent page): they stay in the corpus, because the
bot meets the same walls, and count only where they have targets.

**Task success with the real model** is a second level (below): the relaybrowser bot on mmdev drives the Relay Lab
(simulator 58C08412) through the real Hermes plugin, with tasks whose success is checked on the page.

### Before (f3ada8a995)

BEFORE_TABLE

## Design

Everything below runs in the isolated world, as before. Ideas are credited where they come from (page-agent
`packages/page-controller/src/dom/dom_tree/index.js` at d8dd334, browser-use 0.5.9/0.13.14 serializer, Playwright's
`ariaSnapshot.ts`/`roleUtils.ts` at bfec7a4, Stagehand at 7720c3f; MIT, Playwright Apache-2.0; no code is copied).

### D1. Reachability: the visible rectangle and five probes (browser-use 0.5.9, page-agent `isTopElement`)

Replace the centre probe with: the element's box clipped to the viewport **and to every ancestor that clips
overflow** (the visible rectangle), then five probes in it (centre and four inner points). The element is on screen
if any probe hits it or a descendant (through open shadow roots), or one of its labels. When the visible rectangle is
empty because a **scrolling** ancestor clips it, the element is *in a scroll area* (D5), not gone. When every probe
lands on something unrelated, the element is covered only if that something paints (a background that is not
transparent, an image, video, canvas or iframe, or text of its own); a transparent layer over a control does not
hide it (browser-use's paint-order rule). The tap point becomes the centre of the visible rectangle (half-clipped
toolbars), and `reveal` also scrolls a clipping container, not only the page.

### D2. Icon controls inside clickable regions (Playwright's click-target root, browser-use's distinct child)

Keep "only the node that introduces `cursor: pointer` is listed", but also list a descendant of such a region when it
is a **distinct icon target**: no text of its own (or one or two characters: "+", "×", "…"), an icon inside (svg,
img, `i`, a class naming an icon), a box between 8 and 96 px, and at most 40% of the region's area. Its tap point is
its own centre. The outermost such node wins (a span wrapping an svg is listed, the svg is not). This is what makes
the ASC-style "+" beside a clickable heading tappable by index.

### D3. Hidden from assistive tech is not hidden from the finger; disabled is shown

`aria-hidden="true"` on a visible control no longer drops it, unless it also has `tabindex="-1"` (the usual
"duplicate link" pattern); `inert` subtrees are dropped. Opacity no longer decides visibility for elements in the
viewport: the probes do (an opacity-0 input over a styled box is what the finger hits). Disabled controls are listed
with `disabled` (`[12]<button disabled>Next</button>`), so the model knows the form is not ready instead of thinking
Next does not exist.

### D4. Names for icon controls (Playwright's accessible name order, browser-use's image context)

Name = `aria-labelledby` (all ids) → `aria-label` → visible text → for a control in a shadow root without one, the
host's label → `title` → SVG `<title>` / `aria-label` inside → `img` alt or title → a descendant's `aria-label` →
`data-tooltip`, `data-tip`, `data-title`, `data-original-title`, the `aria-describedby` text. A control still
without a name gets a **hint**: an icon name from `<use href="#icon-plus">` or a class token (`icon-plus`,
`fa-trash`, `add`, `close`, `menu`, `more`, `search`, `edit`, `share`, `settings`, `filter`, …) and the nearest text
in its row (left, then above, within the viewport): `[7]<button hint="plus, next to “People”"></button>`.

### D5. Scroll areas (page-agent `data-scrollable`, browser-use `|scroll|`)

A vertical scroll container on screen that hides controls gets one line, like the existing SIDEWAYS line:
`SCROLL AREAS: “New User” [3]–[9] has 5 more controls below: scroll {direction: down, index: 9}`. A full snapshot
(`full: true`) lists elements clipped by a scroll container too, marked as off screen like elements below the fold.

### D6. A coordinate tap when there is no index (Playwright MCP's xy tools, OpenAI CUA's pixel space)

`client_browser_tap_at {x, y}`: a tap at a point of the screenshot. Screenshots become exactly the viewport's CSS
pixels (390 wide on an iPhone), so screenshot pixels and tap coordinates are one space and nothing is scaled by the
model. The device finds the deepest element at the point (through open shadow roots and same-origin frames), rings
it, taps it with the same finger sequence as `click` at that exact point, and says what it hit and, if that is a
listed element or inside one, its index: `tapped <button hint="plus"> at (122, 304) = [7]`. A point inside a
cross-origin frame, a closed shadow root or a canvas is tapped on the outermost element the page script can see,
and the result says so (the tap may not reach inside: try it, and only if nothing changes, say what you see).
`client_browser_type` without `index` types into the focused field (after a `tap_at` on a field that has no index).

### D7. Set-of-marks screenshots (browser-use's highlights, drawn natively)

`client_browser_screenshot {annotate: true}` draws thin boxes and index badges **on the bitmap in Swift**, from the
frames of the observation it returns, not in the page's DOM (the page cannot see or disturb them, and nothing
reflows). Badges go above small targets so they do not cover the icon. The result says: "image 390×844 px = page
CSS px; numbers are [N] of this observation; tap anything unnumbered with client_browser_tap_at".

### D8. Guidance: hand over only what only the person may do

GUIDANCE, the tool descriptions and the Relay skill say: hand over only for signing in, passwords and codes,
captchas, payment, and choices that are the person's to make. A control you can see but that has no index is never
a reason to hand over: take `client_browser_screenshot {annotate: true}` and `client_browser_tap_at` it. A popup in
the way: close it (Escape, its close control, `tap_at`) before handing anything over.

### Not done, and why

- **A page-world listener hook** (what the reference uses): it would put our code where the page can see and tamper
  with it, and the isolated world is a safety property (offscreen doc, "What a staged page can reach").
- **Stable indexes across snapshots** (browser-use's backend ids, Playwright's refs): the contract numbers each
  observation and `*` marks new elements already; changing that is a protocol change for a small gain.
- **Real touches** (synthesised `UITouch`): private API; synthetic events reach everything the page script can see.

### Safety

The script stays in the isolated world. `tap_at` is a page action like `click`: the person-in-control refusal, the
staged page's first-responder refusal and the consent gate apply to it unchanged (it is not an input action: it
never types). Secret fields stay masked in every result, `type` without an index included. A tap at a point refuses
nothing new; it can only reach what a `click` by index could, plus elements the page script sees but did not list.

## Review

An independent review of the design (Fable, effort high) read the design, the driver at f3ada8a995 and the first
draft of the code, and returned 30 corrections (21 MUST). What changed because of it:

| # | Correction | Decision |
| --- | --- | --- |
| 1 | The trace does not prove the cursor-inheritance cause; `[2]<clickable>People</clickable>` sorts above the page title, so it is probably a section switcher, not the heading beside the "+" | Accepted: the diagnosis now lists the drop paths without a "best fit", and the fix does not depend on which one it was (D6). A one-line read-only check for the owner's phone is in "Unverified". |
| 2 | Gepetto's wrapper rule skips a control that wraps an INTERACTIVE descendant even when that descendant is not listed (hidden input, opacity 0): nothing is listed | Accepted: two passes, a wrapper is listed when nothing inside it was (fixture case R). |
| 3 | Fixture case E did not hide the centre; no transparent-layer, opacity-0-input, wrapper or honeypot cases | Accepted: E fixed; cases N (catcher, negative), P (custom checkbox), Q (honeypot, negative), R (wrapper) added. |
| 4 | A transparent layer that receives hit tests does take a finger's tap (click-outside catchers, shields) | Accepted: anything hit-testable covers, except a transparent layer about the control's own size (IoU ≥ 0.5); a layer over half the viewport always covers; no hit at all is not listed. |
| 5 | Tap at the probe that hit, not the clip-rect centre (sticky headers are not in the clip) | Accepted: `NS.tapPoint` returns the first probe that reaches the element; wrapped links probe each fragment. |
| 6 | `scrollIntoView` also scrolls `overflow: hidden` carousels | Accepted: `revealInContainers` sets `scrollTop/Left` on `auto`/`scroll` panels only; the page case keeps the old behaviour. |
| 7 | Rank before truncating | Accepted in part: dialog, pinned bars, fields, then reading order, and `notListed` counts what was cut. Ranking new elements first is not done (the script does not know the previous observation). |
| 8 | D2 as drafted lists every chevron, caret and avatar | Accepted with one change: no letters or digits, 16–64 px, aspect 1:2–2:1, region has text outside, an action signal (own label/title/tooltip/role/tabindex, own background or border, or an action icon word, not a decorative one), at most 2 per region and 12 per snapshot. The area limit is 40% of the region, not the suggested 25%: a heading with its "+" (ASC's shape) is small, and the fixture's title row measured 26%. |
| 9 | The draft's visible text dropped the opacity test (invisible text is an injection channel); opacity-0 elements only as native checkbox/radio/file/select over a visible label or box, never text inputs or links | Accepted as stated (case Q). `isVisible` used by blockers and consent is untouched. |
| 10 | Cap disabled controls; `:disabled`; fail a click on a disabled control | Accepted: fields and buttons that move a form on, at most 5; `:disabled` (fieldsets); `click` and `tap_at` refuse a disabled control. Measured on the simulator: a synthetic click on a disabled button still ran the page's listener (case J), so the refusal is needed. Starring a disabled→enabled flip is not done. |
| 11 | `iconWord` matched bare class words; cap hints; Extras' `label()` returned `el.value` (a password's text) | Accepted: icon words come from `<use>`, `data-icon`, `data-testid`, icon-prefixed classes and icon fonts only; hints ≤ 40 characters; `label()` never returns a secret field's value. |
| 12 | Off-screen marker for full snapshots; panels in `scrollDescription`; virtualised lists | Off-screen marker: accepted. The others are open. |
| 13 | Performance: a call over 10 s closes the page as frozen | Accepted: icon and hint passes are skipped above 15,000 elements; timings are in the tables (simulator and Mac). Phone timing is unverified. |
| 14 | Bind a `tap_at` to its screenshot | Accepted: the executor keeps the page's state at the screenshot (URL, document token, scroll, visual viewport) and refuses `stale_screenshot` / `no_screenshot`; any other page action clears it. |
| 15 | Prove the coordinates; one scale for both axes; the tool text "one pixel per CSS pixel" is false when zoomed | Accepted: calibration on the simulator (below); one scale; the text says "pixels of this image". The calibration found a real bug: zoomed in, WebKit reports `visualViewport.offsetTop` = `scrollY`, so the origin now comes from `pageTop − scrollY`. |
| 16 | Snap like iOS; refuse a page-sized background | Accepted: within 12 px of a listed element; `nothing_there` with the nearest indexes. |
| 17 | `type` without an index could type into a field the person focused | Accepted, and the argument was dropped: `tap_at` gives a field it hits an index, and `type` with that index keeps every typing guard. |
| 18 | Be honest about reach | Accepted: `not_reachable` for a frame of another site and a closed shadow root (nothing dispatched); `<select>` and file inputs name the right path; `inputmode=none` on a field `tap_at` focuses. Offscreen probes for a file input or `window.open` through `tap_at` are not added (the guards are page-level; unverified). |
| 19 | The annotated screenshot observed twice | Accepted: the result is the marked observation itself; the bitmap is retaken once if the page moved while it was taken. (Gepetto's DOM marks were also wrong with hoverables; they are no longer used.) |
| 20 | Badge legibility | Accepted: 12 px heavy with an outline, JPEG 0.85. |
| 21 | Brakes in the guidance | Accepted: confirm submits / sends / buys / deletes / invites / access changes; at most two `tap_at` tries per target; hand over for a missing index only on `not_reachable`; dialogs about the task are not "popups". A tool-enforced `hand_over` kind is not done. |
| 22 | The harness extracted two sources, the app evaluates three | Already fixed in the draft; the harness also records `observe === 2`. |
| 23 | The reference shared D1's five probes; scoring credited a card for a link inside it | Accepted: the reference uses a 17-point grid; scoring is by effect: each listed element is credited with the innermost reference target on the chain from the node a tap on it is dispatched to, one target per element. |
| 24 | Anti-gaming: precision, duplicates, gates, held-out sites | Accepted: precision and duplicates are reported; gates (precision within 2 points, tokens within +15%, no site loses a target unexplained) are printed by `score.py`; 26 held-out entries were added before tuning and are reported separately. |
| 25 | Reference noise; alternate driver order | Driver order alternates per entry. The reference's own blind spots are noted; no hand labelling. |
| 26 | macOS is a proxy for relative detection only; validate on the simulator | Accepted: the same corpus through `AgentPage` on the simulator (`LabDrivingProbe`), agreement in the tables; tap_at calibration on the simulator. |
| 27 | Tap by visible text | Not done in this change; see "Open". |
| 28 | Cross-origin frames | Not done: WKWebView has no public API to list frames. |
| 29 | Sticky numbers | Not done (changes what an index means between observations). |
| 30 | Dialog scoping line, wait_for, swipe, batch fill, WebKit AX tree | Open. |


## Android

Not ported in this change. The port follows `~/Developer/relay-android/docs/relay/AGENT-BROWSER.md` §3.1 and §4:

- **Script.** `PageScriptObserve` is one more raw string: extract it verbatim into
  `assets/relay-agent/observe.js` and evaluate it between `page-script.js` and `extras.js`, as `AgentPage.ensureScript`
  does, under the per-WebView namespace (§4.1). It uses only DOM APIs; on Android it runs in the main world, so the
  §4.1 prelude must also capture `elementFromPoint`, `getClientRects`, `CSS.escape`, `customElements.get` and
  `visualViewport` before the page runs. The extras' `tapAt`, `viewState`, `revealInContainers` and the disabled-click
  refusal come with `extras.js`.
- **Model text.** `observe.PageSnapshot` gains `disabled`, `hint`, `offscreen` and the `SCROLL AREAS` line exactly as
  `Vendor/PageSnapshot.swift` renders them (the unit tests in `DrivingSnapshotTests.swift` are the spec).
- **`tap_at`.** Android can do better than iOS here: the point can go to the WebView as a native `MotionEvent`
  (§4.2's "native" column: trusted, reaches cross-origin frames, closed shadow roots and canvas apps). Keep the iOS
  refusals for a stale screenshot, a disabled control, a `<select>` and a file input, but answer `not_reachable` only
  when the native path is off. Coordinates: screenshot pixels map to CSS pixels through `visualViewport` as on iOS
  (`NS.toCss`); for a native event, CSS px × `devicePixelRatio` × the WebView's scale, measured with the calibration
  pages (`fixtures/calib.html`, `calib-wide.html`) on the emulator, pinch and scroll included.
- **Screenshots.** Draw the marks on the bitmap in Kotlin from the observation's frames (badges above small targets,
  12 px heavy with an outline), at one image pixel per screenshot pixel; record the view state for the stale check.
- **Eval.** The harness's record format is engine-neutral: an Android probe that posts records to `probe-server.py`
  (as `LabDrivingProbe` does) gets the same scoring and the same before/after tables.
- **Hermes.** Nothing Android-specific: the plugin and skill changes are shared.

