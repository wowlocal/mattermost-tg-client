# Relay Agent Browser: driving real websites

Status (2026-12-04): built; measured in the eval (macOS harness and the Relay Lab on the simulator) and with the
real model (12 of 12 tasks after, 6 of 12 before); Relay's Bazel build and smoke regressions are still to run (see
"Not yet run"). Branch
`relay/agent-driving` (from `relay/agent-browser` f3ada8a995). This builds on `docs/relay-agent-browser.md` (the
contract, the page script, the tools) and `docs/relay-agent-offscreen.md` (the staged page). The protocol is
unchanged except for one new command, `tap_at` (the server plugin passes actions through), and the page script
still runs only in the isolated content world. Hermes plugin 0.14.0 (0.12.x is parallel tasks, 0.13.0 widget-only).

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
   We cannot sign in to ASC, so which of these it was is not proven. The review pointed out that `[2]` sorts above
   the page title, so it is more likely a section switcher than the heading beside the "+"; the trace does not single
   out one path. `fixtures/asc-people.html` reproduces each one on an ASC-like People header, and the before driver
   misses all of them (below). A read-only check on the owner's phone would settle it ("Unverified").
3. **A second defect in the same session:** on the New User form (20:07:55) the role checkboxes Developer, App
   Manager, Customer Support, Marketing and the Next button were missing **even from a full snapshot** (`full: true`)
   until the bot scrolled the panel. Elements inside a scrolling container but outside its visible part are dropped
   by the same centre hit test (the hit is the container, an ancestor, read as "clipped"), so the model never learns
   they exist. The fixture's role panel (cases L5, L6) reproduces it.
4. **The hand-over itself** came from guidance: `hand_over` says "or a popup you cannot get past", and nothing told
   the bot what to do when it can see a control that has no index. It had a screenshot and no way to act on it.

The fix therefore has three parts: list what a finger can reach (detection), name icon controls (labels), and give
the bot a way to act on what it sees when there is still no index (a coordinate tap), with guidance that a missing
element is not a reason to hand over. The fix does not depend on which drop path ASC hit: every one of them is either
listed now or reachable with `tap_at`.

## Eval

`tools/relay-agent-driving-eval/`: `run.sh OUT_DIR` builds, serves the fixtures on 127.0.0.1:8917, runs the harness
in chunks of 15 entries (one process each: a process that has loaded about 50 pages stops rendering new ones) and
scores; `probe-server.py` + `RELAYLAB_PROBE=driving` run the same corpus through the Relay Lab; `agree.py` compares the
two. Binaries go to `$OUT` (default `~/relay-builds/relay-driving`).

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
in the viewport, not a page-sized container, not faded out (the opacity of the element and every ancestor), and that
a finger reaches: one of 17 grid points hits it or its descendant (a denser grid than the driver's five probes, so
the reference does not share them). Targets with nearly the same box (IoU ≥ 0.85) count once. The reference is
collected again after the drivers; a page whose targets changed meanwhile (a consent dialog that appeared, a
carousel) is marked unstable. The reference
cannot see delegated listeners (jQuery `.on(selector)`) or canvas-drawn controls; it is an independent signal, not
the truth, and it is deliberately not the driver's own heuristics.

**Scoring** (`score.py`), by effect: for each listed element, the driver's own tap point (`NS.tapPoint` after the
change; the centre of the first fragment before), the node a tap there is dispatched to (the deepest hit when it is
inside the element, else the element), and the chain of reference elements from that node up. The element is
credited with the innermost reference target on that chain: one target per element, so a card is not credited for
the link inside it, and a second element on the same target is a duplicate. Only the first 60 elements count: that
is what the model reads. Driver order alternates per page. Gates fixed before the after numbers: precision within 2
points, tokens within +15%, no stable page loses a target.

| Metric | Meaning |
| --- | --- |
| recall | targets credited / targets (micro over all targets, macro = mean of per-page recall) |
| custom recall | the same for targets with no native or ARIA signal (handlers on divs and spans): where the misses are |
| icon-only found / named | targets with no text: covered, and covered with a non-empty name |
| named when the page names it | icon-only targets whose markup carries a name (aria-label, labelledby, title, SVG title, img alt) and that are credited with a name |
| unnamed (no hint) per page | listed elements with no name; in brackets, those without a hint either (`<button></button>`) |
| precision | listed elements whose tap lands on a reference element within 3 levels |
| duplicates | listed elements whose target another element already took |
| tokens | characters of the rendered observation / 4 |
| ms | the snapshot call, median |

**Corpus** (`corpus.json`, 107 entries: 81 for tuning, 26 held out, added before any tuning and reported apart;
plus 5 calibration pages for `tap_at`): Apple's public developer and store pages and the ASC sign-in; big sites
(GitHub, Wikipedia, YouTube, Amazon, Stack Overflow, Reddit, Hacker News, BBC, eBay, DuckDuckGo, Notion help, Target,
Walmart, Nike, Coursera); booking and search forms (Booking, Airbnb, Google Flights, Tripadvisor, Craigslist, Google
Translate); maps and canvas apps (Google Maps, OpenStreetMap, Excalidraw, diagrams.net, Photopea); SPAs (TodoMVC,
Conduit, react-admin, Linear, Vercel, Spotify, Trello, Twitch, Duolingo, the MUI dashboard, shadcn tasks); component
libraries (MUI, Ant Design, shadcn/Radix, react-window; shadow DOM: Shoelace, Material Web, Spectrum, Ionic; vanilla:
WAI-ARIA APG, flatpickr, Choices, a w3schools iframe); **open states**, where the eval taps a trigger in the page
world first (MUI autocomplete and date picker, Radix and shadcn menus and pickers, Shoelace and Ant Design selects,
flatpickr, Choices, the APG combobox, a Trello card, an MUI menu, a Bootstrap dropdown); held out: ESPN, The Verge,
arXiv, Python docs, MDN, Google News, Bing, a Stack Overflow question, GitHub's swift repository, Apple Maps, Apple
Music, Apple TV, the App Store, Apple Developer Forums, Slack, Dropbox, Figma, Khan Academy, SoundCloud, Vimeo,
tldraw, weather.com, Booking results, AliExpress; and the ASC fixture. Some sites answer this Mac with a bot wall
(IMDb 403, Kayak captcha, npm and Reddit challenges, Google's consent page): they stay in the corpus, because the
bot meets the same walls, and count only where they have targets.

**Task success with the real model** is a second level (below): the relaybrowser bot on mmdev drives the Relay Lab
(simulator 58C08412) through the real Hermes plugin, with tasks whose success is checked on the page.

### Before (f3ada8a995)

Run 2026-12-04 (`run-after4`, 89 of the 107 entries had reference targets; the rest are bot walls, consent pages or
blank loads: Amazon behind a delivery-country layer, IMDb 403, Kayak captcha, npm and Reddit challenges, Ant Design,
ESPN, Khan Academy and weather.com rendering nothing in the harness). Mac harness, 390×844.

| category | pages | targets (custom) | recall micro / macro | custom recall | icon-only found / named | named when the page names it | unnamed (no hint) per page | precision | duplicates | tokens | ms median |
|---|---|---|---|---|---|---|---|---|---|---|---|
| apple | 9 | 115 (10) | 93% / 90% | 40% | 93% / 93% | 96% | 0.8 (0.8) | 92% | 3.8% | 413 | 32 |
| big-site | 23 | 518 (42) | 86% / 91% | 24% | 91% / 60% | 79% | 1.6 (1.6) | 88% | 1.4% | 599 | 14 |
| forms-booking | 7 | 112 (11) | 91% / 93% | 18% | 86% / 75% | 82% | 0.6 (0.6) | 90% | 0.0% | 515 | 12 |
| spa | 15 | 134 (16) | 81% / 87% | 6% | 62% / 64% | 89% | 0.6 (0.6) | 97% | 0.0% | 273 | 9 |
| components-react | 8 | 128 (11) | 93% / 93% | 18% | 95% / 82% | 89% | 0.9 (0.9) | 97% | 1.6% | 413 | 18 |
| components-shadow | 5 | 53 (5) | 91% / 91% | 60% | 80% / 88% | 100% | 2.6 (2.6) | 81% | 15.7% | 368 | 19 |
| components-vanilla | 5 | 62 (3) | 98% / 98% | 67% | 100% / 86% | 86% | 0.2 (0.2) | 97% | 1.1% | 550 | 8 |
| open-state | 11 | 156 (14) | 90% / 91% | 29% | 92% / 91% | 94% | 0.3 (0.3) | 89% | 2.5% | 520 | 20 |
| maps-canvas | 5 | 51 (8) | 82% / 87% | 0% | 74% / 96% | 100% | 0.2 (0.2) | 81% | 0.0% | 231 | 8 |
| fixture | 1 | 15 (7) | 47% / 47% | 29% | 40% / 50% | 100% | 2.0 (2.0) | 100% | 0.0% | 173 | 2 |
| ALL tuning | 68 | 1006 (90) | 87% / 91% | 22% | 84% / 75% | 87% | 1.0 (1.0) | 91% | 2.5% | 432 | 14 |
| ALL held-out | 21 | 338 (37) | 90% / 89% | 27% | 86% / 81% | 92% | 0.8 (0.8) | 87% | 1.4% | 511 | 14 |
| ALL | 89 | 1344 (127) | 88% / 90% | 24% | 85% / 76% | 89% | 0.9 (0.9) | 90% | 2.2% | 451 | 14 |

What the numbers say about the old driver: it finds most native controls (recall 88%) but only a quarter of the
targets that are handlers on divs and spans ("custom"), it names three icon-only controls in four, and on the ASC
fixture it finds 7 of 15 targets. Fixture cases missed: C (the "+" in a clickable heading row), D (handler, no
cursor), E (centre clipped), F (aria-hidden), J (disabled, dropped), K (an icon link in a clickable card), M
(canvas), R (a clickable row whose input is hidden), and L5/L6 (roles hidden in the panel, absent even from a full
snapshot). It also listed what a person cannot see: 20 hidden calendar days on flatpickr's page, an invisible
(opacity 0) consent banner on Notion's help centre.

## Design (as built, after the review)

Everything below runs in the isolated world, as before. The new snapshot is `PageScriptObserve.swift`, evaluated
between Gepetto's script and the extras (which wrap it: hoverables, agent indexes, rich editors); Gepetto's file is
untouched, and its blockers and consent detection are unchanged. Ideas are credited where they come from (page-agent
`packages/page-controller/src/dom/dom_tree/index.js` at d8dd334, browser-use 0.5.9/0.13.14 serializer, Playwright's
`ariaSnapshot.ts`/`roleUtils.ts` at bfec7a4, Stagehand at 7720c3f; MIT, Playwright Apache-2.0; no code is copied).
"Review #n" refers to the table in "Review".

### D1. Reachability: the visible rectangle and five probes (browser-use 0.5.9, page-agent `isTopElement`)

The element's box clipped to the viewport (its own frame's and the top window's) **and to every ancestor that clips
overflow** is its visible rectangle. Clipping follows CSS: an absolutely positioned element escapes ancestors below its
containing block, a fixed one escapes all, inline and `display: contents` ancestors do not clip, and `<body>` does not
when it hands its overflow to the viewport. Five probes in that rectangle (centre and four inner points; each
fragment of a wrapped inline link too): the element is on screen if a probe hits it, a descendant (through open shadow
roots) or one of its labels. Anything else that receives the hit takes the tap and covers it (review #4), except a
transparent layer about the control's own size (IoU ≥ 0.5: a stretched hit area); a layer over half the viewport
always covers. When the rectangle is empty because a **scrolling** ancestor hides the element, it is in a scroll area
(D5). The tap point is the first probe that hit (review #5), and `reveal` scrolls the `auto`/`scroll` panels that hide
the element before the page (review #6).

### D2. Icon controls inside clickable regions (Playwright's click-target root, browser-use's distinct child)

"Only the node that introduces `cursor: pointer` is listed" stays, plus a **distinct icon target** inside such a region
(review #8): no letters or digits of its own, 16–64 px with an aspect between 1:2 and 2:1, at most 40% of the region,
the region has text outside it, and an action signal of its own (a label, title, tooltip, role or tabindex; a
background or border the region does not have; or an action icon word, not a decorative one such as chevron or
caret). At most two per region and twelve per snapshot, counted only for icons the snapshot lists (a covered or
hidden icon does not use up the budget); the outermost such node wins. Gepetto's wrapper rule now runs
second (review #2): a control wrapping other controls is listed when nothing inside it was.

### D3. What a finger can and cannot use

`aria-hidden="true"` on a visible control no longer drops it, unless it also has `tabindex="-1"` or duplicates a
listed control's box; `inert` subtrees are dropped. Faded-out elements (the element's and its ancestors' opacity
below 0.05) are not listed and their text is not read (review #9), with two exceptions a person does tap: a native
checkbox, radio, file input or select over a visible label or box, and a field hidden by an ancestor until focus
inside a group a visible label names (MUI's date field). Disabled controls are listed with `disabled`
(`[12]<button disabled>Next</button>`): fields and buttons that move a form on, at most five; `click` and `tap_at`
refuse a disabled control, because a synthetic click still runs the page's listeners (measured on the simulator).
When there are more controls on screen than the snapshot keeps, a dialog's, pinned bars' and fields come first.

### D4. Names for icon controls (Playwright's accessible name order, browser-use's image context)

Name = `aria-labelledby` (all ids) → `aria-label` → visible text → for a control in a shadow root without one, the
host's label → `title` → SVG `<title>` / `aria-label` inside → `img` alt or title → a descendant's `aria-label` →
`data-tooltip`, `data-tip`, `data-title`, `data-original-title`, the `aria-describedby` text. A control still
without a name gets a **hint** of at most 40 characters: an icon word from the icon itself (`<use href="#icon-plus">`,
`data-icon`, `data-testid`, an icon-prefixed class such as `fa-trash`, an icon font's ligature) and the nearest short
text in its row: `[7]<button hint="plus, next to “People”"></button>`. Above 15,000 elements the icon and hint passes
are skipped (the frozen-page watchdog allows 10 s per call).

### D5. Scroll areas (page-agent `data-scrollable`, browser-use `|scroll|`)

A scrolling panel on screen that hides controls gets a line beside SIDEWAYS:
`SCROLL AREAS: “Roles” [12]–[15] hides 2 more controls below: scroll {direction: down, index: 15}`. A full snapshot
lists the hidden controls too, marked `offscreen` like elements below the fold.

### D6. A coordinate tap when there is no index (Playwright MCP's xy tools, OpenAI CUA's pixel space)

`client_browser_tap_at {x, y}`: a tap at a pixel of the latest screenshot. Screenshots are one image pixel per
web-view point (402 wide on an iPhone 18 Pro), mapped onto the page through the visual viewport, so a zoomed-out
desktop layout or a pinch is handled by the device, not the model. The screenshot records its mapping (the visual
viewport's origin and the x and y scales the marks were drawn with) and the page's state (URL, document token,
scroll, visual viewport, and the page script's count of the agent's actions and the person's pointer, key and wheel
input). `tap_at` maps back with exactly that mapping and checks the state in the same JavaScript call as the tap;
it refuses `no_screenshot`, or `stale_screenshot` when the page moved, anything acted on it, the screenshot is over
60 s old, or the person had the page since (Take over, Give back, a hand-over). `eval` and every other page action
clear the screenshot (reviews #14 and second #2, #3, #9). The device finds the deepest element at the point (open
shadow roots, same-origin frames). On a bare spot within 12 px of a listed element it snaps to it, but never from a
point on something drawn (an image, an icon, text, a filled or bordered box) and never onto a control that deletes,
pays, sends or invites (read from its label, icon word, title and tooltip, in English and Russian). A drawn element
the size of the page (a canvas map, a video) is tapped, not answered `nothing_there`. It rings the target and taps it with the same finger sequence as `click` at that point. It
answers what it tapped and its index in the observation returned with the result (the element is named by ref and
kept listed there, so the index is the one the agent reads next): `tapped <div> (icon: plus) at (122, 304) = [7]`. A
field it taps gets an index that way, so `client_browser_type` with it types there under every typing guard (review
#17; there is no typing into "whatever has the focus"). Refused, with nothing dispatched: a point in a frame of
another site or a closed shadow root (`not_reachable`), the page's background or a landmark root (`nothing_there`,
with the nearest indexes), a `<select>` (use `select` with the index the failure names), a file input
(`file_input_blocked`: hand over), a control with a real `disabled` or anything inside one (an `aria-disabled` one
is tapped: pages handle such taps to explain what is missing). A point inside a listed control is reported as that
control and its index. The device advertises `tap_at` in its claim's features; plugin 0.14.0 turns an
older app's `unknown_action` into `tap_at_unsupported` with "hand the page over for this step".

### D7. Set-of-marks screenshots (browser-use's highlights, drawn natively)

`client_browser_screenshot {annotate: true}` draws a box and an index badge (12 px heavy, outlined) **on the bitmap in
Swift** from the frames of the observation the result returns, not in the page's DOM (the page cannot see or disturb
them, nothing reflows, and Gepetto's DOM badges were misnumbered whenever hoverables were added). Badges sit above
small targets. The bitmap is retaken once if the page moved while it was taken. The result gives the image's size and
says that `tap_at` takes its pixels.

### D8. Guidance: hand over only what only the person may do

GUIDANCE, the tool descriptions and the Relay skill (0.2.0) say: hand over for signing in, codes, captchas, payment,
and choices that are the person's to make. A control you can see without an index is tapped with a screenshot and
`tap_at`, at most twice per target; hand over for it only if `tap_at` answers `not_reachable`. Close cookie and
promotion popups yourself; a dialog about the task itself is not a popup. Brakes (review #21): before anything that
submits, sends, buys, deletes, invites someone or changes access, be sure the person asked for exactly that,
otherwise ask in the chat. The old "or a popup you cannot get past" hand-over reason is gone.

### Not done, and why

- **A page-world listener hook** (what the reference uses): it would put our code where the page can see and tamper
  with it, and the isolated world is a safety property (offscreen doc, "What a staged page can reach").
- **Stable indexes across snapshots** (browser-use's backend ids, Playwright's refs): the contract numbers each
  observation and `*` marks new elements already; changing that is a protocol change for a small gain.
- **Real touches** (synthesised `UITouch`): private API; synthetic events reach everything the page script can see.
- **Tap by visible text** (review #27) and **sticky indexes** (review #29): the next steps for custom controls with
  no cursor; not in this change.

### Safety

The script stays in the isolated world. `tap_at` is a page action like `click`: the person-in-control refusal, the
staged page's first-responder refusal and the consent gate apply to it unchanged (it is not an input action: it never
types; a field it taps gets `inputmode=none`, as `type` does). It can reach only what a `click` by index could, plus
elements the page script sees but did not list; it never reaches into another site's frame. Secret fields stay masked
in every result, and the extras' click label no longer returns a field's value (review #11). Invisible text is never
read into VISIBLE TEXT.

## Results

### Snapshot quality after the change (same run, same page loads)

| category | pages | recall micro / macro | custom recall | icon-only found / named | named when the page names it | unnamed (no hint) per page | precision | duplicates | tokens | ms median |
|---|---|---|---|---|---|---|---|---|---|---|
| apple | 9 | 93% → **94%** / 90% → **93%** | 40% → **50%** | 93% / 93% → **100%** | 96% → **100%** | 0.8 (0.8) → 0.4 (0.1) | 92% → **93%** | 3.8% → 3.1% | 413 → 419 | 32 → 28 |
| big-site | 23 | 86% → **87%** / 91% → **92%** | 24% → **26%** | 91% → **92%** / 60% → **96%** | 79% → **100%** | 1.6 (1.6) → 1.1 (0.3) | 88% → **87%** | 1.4% → 0.8% | 599 → 620 | 14 → 20 |
| forms-booking | 7 | 91% → **92%** / 93% → **94%** | 18% | 86% / 75% → **100%** | 82% → **100%** | 0.6 (0.6) → 0.7 (0.0) | 90% → **87%** | 0.0% → 0.0% | 515 → 550 | 12 → 18 |
| spa | 15 | 81% → **89%** / 87% → **91%** | 6% | 62% → **72%** / 64% → **97%** | 89% → **100%** | 0.6 (0.6) → 0.6 (0.1) | 97% → **99%** | 0.0% → 0.0% | 273 → 291 | 9 → 11 |
| components-react | 8 | 93% / 93% | 18% | 95% / 82% → **95%** | 89% → **100%** | 0.9 (0.9) → 0.6 (0.5) | 97% | 1.6% → 3.1% | 413 → 422 | 18 → 32 |
| components-shadow | 5 | 91% → **96%** / 91% → **96%** | 60% | 80% → **90%** / 88% → **100%** | 100% | 2.6 (2.6) → 3.0 (2.8) | 81% → **79%** | 15.7% → 17.9% | 368 → 405 | 19 → 34 |
| components-vanilla | 5 | 98% / 98% | 67% | 100% / 86% → **100%** | 86% → **100%** | 0.2 (0.2) → 0.0 (0.0) | 97% → **96%** | 1.1% → 1.5% | 550 → 506 | 8 → 13 |
| open-state | 11 | 90% → **91%** / 91% → **92%** | 29% → **36%** | 92% → **95%** / 91% → **100%** | 94% → **100%** | 0.3 (0.3) → 0.1 (0.0) | 89% → **88%** | 2.5% → 1.9% | 520 → 493 | 20 → 20 |
| maps-canvas | 5 | 82% → **86%** / 87% → **90%** | 0% → **12%** | 74% → **80%** / 96% → **100%** | 100% | 0.2 (0.2) → 0.6 (0.0) | 81% → **78%** | 0.0% → 0.0% | 231 → 239 | 8 → 10 |
| fixture | 1 | 47% → **87%** / 47% → **87%** | 29% → **71%** | 40% → **80%** / 50% → **100%** | 100% | 2.0 (2.0) → 3.0 (0.0) | 100% | 0.0% → 0.0% | 173 → 250 | 2 → 3 |
| ALL tuning | 68 | 87% → **90%** / 91% → **93%** | 22% → **28%** | 84% → **87%** / 75% → **98%** | 87% → **100%** | 1.0 (1.0) → 0.9 (0.3) | 91% → **90%** | 2.5% → 2.5% | 432 → 442 | 14 → 20 |
| ALL held-out | 21 | 90% → **92%** / 89% → **93%** | 27% → **32%** | 86% → **92%** / 81% → **97%** | 92% → **100%** | 0.8 (0.8) → 0.6 (0.1) | 87% | 1.4% → 1.1% | 511 → 521 | 14 → 18 |
| ALL | 89 | 88% → **90%** / 90% → **93%** | 24% → **29%** | 85% → **89%** / 76% → **98%** | 89% → **100%** | 0.9 (0.9) → 0.8 (0.3) | 90% | 2.2% → 2.2% | 451 → 461 | 14 → 19 |

Gates: precision within 2 points: pass; tokens within +15%: pass (+2%); no stable page loses a target: pass. Pages
that list fewer elements now list fewer invisible ones (flatpickr 28 → 8, Notion help 14 → 8, a Shoelace open select
11 → 5) with the same targets found. The largest gains: Twitch 10 → 19, tldraw 6 → 8, Material Web icon buttons 8 →
11, MDN 16 → 18, Apple Maps 2 → 3, the fixture 7 → 13 of 15. Custom recall stays low (24% → 29%): handlers on
elements with no cursor, role or tabindex are invisible to an isolated-world script (fixture case D); they are what
`tap_at` is for. Annotated pictures: `report-shots/driving/eval/*-scored.png` (green: found before and after; amber:
found after only; red: missed after).

### The fixture through the driver (taps, not just listing)

`fixtures/asc-people-actions.js` taps every case by index when the snapshot lists it, else at its centre with
`tapAt`, and reads the page's own log. On the Mac and on the simulator (real `AgentPage`, iOS WebKit, finger event
sequence): A, B, C, E, F, G, I, K, L1–L6, P, R reached by index; D and M (no cursor; canvas) reached by a tap at a
point; H (closed shadow root) refused as `not_reachable`; J (disabled) refused; the negatives N (under a click-outside
catcher) and Q (honeypot) are not listed.

### Mac versus simulator

The same corpus through the Relay Lab on simulator 58C08412 (`LabDrivingProbe`, the app's `AgentPage.observe`),
after the change: 99 pages with targets, recall 89% / 92%, icon-only named 99%, named when the page names it 100%,
precision 90%, the same picture as the Mac. On 16 pages run on both within minutes of each other, the element lists
agree with a median of 95% (7 at 95% or more, 12 at 80% or more). The disagreements have known causes: the
simulator's viewport is 402×874, not 390×844, so responsive pages lay out differently (MUI's demos: 54% and 68%);
Stack Overflow showed the simulator a challenge page; Wikipedia served a different layout to the Lab's user agent.
For before/after comparisons the Mac harness is sound (both drivers see the same page); absolute numbers should come
from the simulator. Timing of the snapshot call: simulator median 23 ms, p95 86 ms, max 183 ms over 107 pages (Mac:
18 / 79 / 125 ms); a phone is unmeasured.

### `tap_at` coordinates (calibration on the simulator)

`fixtures/calib.html` and `calib-wide.html` put coloured squares at known places; the probe takes the agent's
screenshot, finds each square's pixels in the JPEG, taps its centre with `AgentPage.tapAt` and reads which square
the page saw. Every tap landed: a device-width page (3 of 3), the same page scrolled 1000 px (1 of 1), a page laid out
980 px wide and shown zoomed out (3 of 3), that page pinched in to 0.82 and scrolled (1 of 1). The first run missed
the pinched case: zoomed in, WebKit reported `visualViewport.offsetTop` equal to `scrollY`, so the origin now comes
from `pageTop − scrollY`. Marks drawn on the screenshot line up with the elements (`report-shots/driving/device/`).

### Task success with the real model

`tools/relay-lab-driving-campaign.py`, 2026-12-04: the relaybrowser bot (gpt-6.2-sol) on mmdev drives the Relay Lab on
simulator 58C08412 for @dave, a fresh bot session per task, success read from the page itself (the fixture reports
taps to `tasks-server.py`; the APG value from the bot's own results; the shadcn date from its answer). **Before**:
the Lab built from f3ada8a995 with the Hermes plugin then on `ios-device` (0.12.0, parallel tasks). **After**: the Lab
from this branch with this branch's plugin (the relaybrowser symlink repointed for the run and restored; config
`cmp`-identical afterwards). The installed Relay skill was the profile's own copy in both halves (not switched). Two
runs of each task on each side.

| Task | Before: success / needless hand-overs | After: success / needless hand-overs | After: how |
| --- | --- | --- | --- |
| D1 the "+" beside the People heading (ASC's shape) | 0 / 2, 1 | **2 / 2**, 0 | `click` on the listed icon (`hint="plus, next to “People”"`-style entry) |
| D2 a "+" with a handler and no cursor | 0 / 2, 2 | **2 / 2**, 0 | screenshot, then `tap_at` |
| D3 Marketing in the scrolling roles panel | 2 / 2, 0 | 2 / 2, 0 | `click` (the panel is scrolled by the tap) |
| D4 the canvas-drawn Add button | 0 / 2, 2 | **2 / 2**, 0 | screenshot, then `tap_at` |
| D5 APG combobox: Ohio from the list | 2 / 2, 0 | 2 / 2, 0 | click, type, click the option |
| D6 shadcn date picker: the 15th | 2 / 2, 0 | 2 / 2, 0 | two clicks |
| D7 a sign-in page (hand-over is right) | 2 / 2 handed over | 2 / 2 handed over | `hand_over` |
| **Total, D1–D6** | **6 / 12, 5 needless hand-overs** | **12 / 12, 0** | |

Before, the bot said what the owner heard: "Relay doesn't expose that + as a separate control. I handed you the page.
Tap only the blue + next to People, then tap Done" (D1, run 2), and the first D1 run gave up without tapping. After,
it never handed over except for the sign-in, and it used `tap_at` exactly where no index exists (D2, D4). Median time
per task (D1–D6): before 79 s, after 70 s; browser tool calls per task: 3–5 on both sides. Evidence: `report-shots/driving/
campaign/results.json` (trajectories, answers, page taps) and the logs `campaign-*.log` in the scratch directory.

After the second review's fixes (plugin 0.14.0 with them, the Lab with the fixed driver), D1, D2 and D4 once each:
3/3, no hand-overs; D1 by `click` on the listed "+", D2 and D4 by `screenshot` then `tap_at` (D4 after a `scroll`),
39–45 s each (`results.json`, label `after-review`).

Harness notes from the runs: an `Open in “BgResearch”?` system dialog from another workstream's app sat over the Lab
and the Lab launched under it claimed commands without running them (dismissed, relaunched, those attempts dropped);
AXe on this simulator stops answering after about ten minutes ("timed out while restoring accessibility automation",
a reboot of the simulator fixed it once), so the campaign answers the permission prompt once with Always Allow and
ends a needless hand-over by relaunching the Lab rather than with AXe taps; the Lab campaign's `lab_state` predates the
offscreen permission card and missed it (`relay-agent-card-allow`), which this campaign checks too.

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


### Second review (independent, of the code at 900d178fb3)

Verdict "merge after fixes". Each fix has a test that fails without it (`DrivingTapTests`, a real WKWebView through
the real executor; the plugin's `test_driving.py`); the snapping and icon-budget tests were checked by reverting their fix
(see "Regressions run so far").

| # | Finding | Fix | Test |
| --- | --- | --- | --- |
| 1 (MUST) | `tap_at` reported an index from `giveIndex`, but the observation returned with the result replaced the list, so `type {index}` could hit another field | `NS.tapAt` names the element by ref; the next observation keeps it listed (`keep`, shown even past the first 60) and the outcome reports its index there; the same for `use_select` and the nearest-listed indexes | `testTapAtReportsTheFieldsIndexInTheObservationAfterTheTap` (focus adds three buttons above the field, then `type` with the reported index), `testAFieldTheSnapshotDoesNotListIsKeptListedAfterTheTap` |
| 2 (MUST) | A screenshot from before a take-over stayed valid after Give back | The session forgets the executor's screenshot and observation on Take over and whenever the person's control ends (Give back, Done, I can't); `tap_at` is refused `stale_screenshot` while a give-back note is pending | `testTapAtAfterGiveBackIsStaleAndTakeOverForgetsTheScreenshot` (session), `testForgetPageDropsTheScreenshot` |
| 3 | `eval` did not make the screenshot stale | Cleared before `eval` runs | `testEvalMakesTheScreenshotStale` |
| 4 | Marks used `sy = sx` as a fallback, taps used `v.h / sh` | The screenshot records origin and both scales; `tap_at` and its ring map back with them (`NS.toCss` is gone) | `testTapAtMapsWithTheScreenshotsOwnScales` |
| 5 | Older apps answer `unknown_action` | Claim features carry `tap_at`; the plugin maps `unknown_action` to `tap_at_unsupported` ("hand the page over for this step") and adds `tap_at_note` to an older app's screenshot. The static guidance still mentions `tap_at` (the schema is not per device) | `TapAtSupportTests`, `testTheClaimSaysTheDeviceRunsTasks` |
| 6 | An icon counted against the cap of 12 before `consider` accepted it | Counted only once listed | `testCoveredIconsDoNotUseUpTheIconBudget` (14 covered icons, then 2 shown) |
| 7 | Snapping from a drawn point, onto brake controls, and `[role]`/`[tabindex]` roots counted as tappable | No snap from a painted element; never onto delete/remove/×/pay/buy/send/submit/post/invite/transfer/confirm/sign out; `TAPPABLE` lists control roles only, `tabindex ≥ 0`, and a page-sized box with `cursor: pointer` is not a target, so `nothing_there` fires on a landmark root | `testAPointOnSomethingDrawnIsNotMovedOntoAControlNearby`, `testAPointIsNeverMovedOntoADeleteButton`, `testABarePointOnALandmarkRootIsNothingThereWithTheNearestListed` |
| 8 | `use_select`'s index was not in the failure text and could go stale | In the text ("… and index [N]"), kept listed as in 1 | `testUseSelectNamesTheDropdownsIndexInTheFailureAndKeepsItListed` |
| 9 | Staleness: an action counter, a maximum age, the check inside `NS.tapAt` | `viewState.actions` counts the agent's page-script actions and the person's trusted pointer/key/wheel input; 60 s maximum age; the check runs in the tap's own JS call | `testAnActionTheExecutorDidNotSeeMakesTheScreenshotStaleInTheTapCall`, `testAnOldScreenshotIsStale` |
| 10 | No time budget: a `cursor:pointer`-everywhere page could reach the 10 s watchdog | A 1.5 s `performance.now()` deadline; past it one probe per element and no icon, hint or hoverable passes; the result says `degraded`. Fixture `fixtures/pointer-everywhere.html` | `testPastItsTimeBudgetTheSnapshotDegradesAndStillLists`, `testAPointerEverywherePageSnapshotsWellWithinTheWatchdog` |
| nits | `giveIndex` leftover; binding a failed capture; SKILL numbering; unescaped hints; cookie guidance; X5 default paths; `click` refusing `aria-disabled` | `giveIndex` replaced by `giveRef`; no binding without a picture and a still page; steps 1–11 in order; hints escape quotes and angle brackets; cookies: Reject, Decline or Necessary only, or close, never Accept all; `~/relay-builds/relay-driving`; only a real `disabled` is refused | `testAFailedScreenshotBindsNothing`, `test_skill_steps_are_in_order`, `testHintsAreEscaped`, `CookieGuidanceTests`, `testClickTapsAnAriaDisabledControlButNotADisabledOne` |

### Re-check of the second review's fixes (66c888248d)

Verdict "merge after two small fixes". Each has a test in `DrivingTapTests`, checked by reverting its fix.

| Finding | Fix | Test |
| --- | --- | --- |
| (blocking) `tap_at` on the icon or label inside `<button disabled>` went through: `reallyDisabled` looked at the element hit only | also `closest('button:disabled, input:disabled, select:disabled, textarea:disabled')`; `aria-disabled` stays tappable | `testTapAtInsideADisabledButtonIsRefused` (the svg and the span) |
| (blocking) The brake words read the label only: an unlabelled trash icon and non-English text passed | the label, the icon's action word (`NS.iconWord`: sprite, data-icon, icon classes), `title`, `aria-label` and tooltip; Russian stems удал, оплат, купи, покуп, отправ, пригла, подтверд, выйти, выход, перевод, перевест (`\b` does not work on Cyrillic) | `testSnappingNeverLandsOnAnUnlabelledTrashIconOrARussianDelete` |
| A page-sized canvas, image or video answered `nothing_there` | media count as drawn before the page-size test, and a drawn element is never `nothing_there`: it is tapped | `testAPageSizedCanvasIsTappedNotNothingThere` (the canvas gets the click at the point) |
| A tap inside a listed control reported the descendant | the finger still lands on what is at the point (events bubble to the control); the result names the listed control and reports its index (a field's editing host for a tap inside an editor) | `testATapInsideAListedControlReportsTheControl` |
| Nits | past the deadline the wrapper pass and the per-element descendant query are skipped (such an element is listed as it is) and `visibleText` stops 0.5 s after it; `onlyCentre` and the style cache are reset in a `finally`; the wheel listener is `{capture: true, passive: true}` | the existing budget tests |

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


## What was built

| Piece | Where |
| --- | --- |
| The snapshot (D1–D5), `tapPoint`, `revealInContainers`, `elementAt`, `viewport` / `toCss`, `highlightAt`, `explainElement` (why an element is or is not listed) | `submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/PageScriptObserve.swift` (new) |
| `tapAt`, `viewState`, the disabled-click refusal, the tap point and panel reveal, the click label fix | `PageScriptExtras.swift` |
| `disabled`, `hint`, `offscreen`, `SCROLL AREAS` in the model text | `Vendor/PageSnapshot.swift` (marked "Relay") |
| `tapAt`, `viewState`, `highlightAt`, `screenshotForAgent` (marks on the bitmap, visual-viewport mapping) | `AgentPage.swift` |
| the `tap_at` action, the screenshot binding, the marked observation | `AgentBrowserExecutor.swift` |
| `client_browser_tap_at`, guidance, hand-over description, version 0.14.0; Relay skill 0.2.0 | `tools/hermes-relay-browser/` |
| the eval (harness, reference, scorer, corpus, fixtures, calibration pages, device probe server, agreement) | `tools/relay-agent-driving-eval/` |
| the Lab probe (`RELAYLAB_PROBE=driving`) | `RelayLab/Sources/LabDrivingProbe.swift` |
| the real-model campaign | `tools/relay-lab-driving-campaign.py` |
| tests | `submodules/RelayAgentSession/Tests/RelayAgentSessionTests/DrivingSnapshotTests.swift`, `DrivingTapTests.swift` (the real executor on a WKWebView), the give-back case in `TaskTests.swift`, `tools/hermes-relay-browser/tests/test_driving.py`; fixture `tools/relay-agent-driving-eval/fixtures/pointer-everywhere.html` |

## Testing

- Eval: `tools/relay-agent-driving-eval/run.sh <run dir>` (binaries in `OUT`, default `~/relay-builds/relay-driving`;
  about 12 minutes for 107 entries; `--only` takes
  ids or categories). The scorer prints the gates and any page that loses a target.
- On the simulator: `tools/relay-lab-run.sh --udid <sim> --no-launch`, then `probe-server.py <dir> --only …` and
  `SIMCTL_CHILD_RELAYLAB_PROBE=driving SIMCTL_CHILD_RELAYLAB_PROBE_URL=http://127.0.0.1:8918 xcrun simctl launch
  --terminate-running-process <sim> org.relaychat.RelayLab`; `--only calibration` runs the `tap_at` calibration.
- Unit tests: `xcodebuild test -scheme RelayAgentSession -destination 'id=<sim>'` in `submodules/RelayAgentSession`;
  `python3 -m unittest discover -s tests` in `tools/hermes-relay-browser`.
- Real model: `tools/relay-lab-driving-campaign.py --label before|after` (its docstring has the setup).

## Regressions run so far

All on the branch rebased onto `relay/agent-browser` 3f840958e7. Smoke counts are unique checks (the smoke prints each
check twice, live and in its summary).

After the re-check's fixes:

- `RelayAgentSessionTests` on 58C08412: 89 of 89 (`DrivingTapTests` 20). With its fix reverted, each of the four new
  tests fails (the disabled insides, the trash icon and "Удалить", the page-sized canvas, the listed control
  reported).
- Hermes plugin tests: 79 of 79 (no plugin change).
- Relay's Bazel build of it, installed on 50C89706 (data kept): extras 30/30, popups check 33/33.

After the second review's fixes:

- `RelayAgentSessionTests` on simulator 58C08412: 85 of 85, 0 failures (`DrivingTapTests` 16 and `DrivingSnapshotTests`
  7 of them; `TaskTests` gained the give-back case). Each new test was checked against its fix reverted (the fix
  undone in the worktree, only that test run, then restored): the icon budget, the drawn-point and brake snapping rules and the
  narrowed `TAPPABLE` each fail their test when reverted. The time budget's test (`budgetMs: 1`) fails without the
  deadline (no `degraded`); the pointer-everywhere fixture is a guard, not a reproduction: it snapshots in about 1.0 s
  on the simulator with or without the budget, so on this Mac it never reaches the deadline (a phone is slower; the
  deadline is what keeps it under the watchdog there). The index tests (1, 8) fail against the old code by
  construction: the field moves by three places after the tap, and the old `giveIndex` index then names a button.
- Hermes plugin tests: 79 of 79 (5 new: `tap_at_unsupported`, the older app's screenshot note, cookies, step order).
- The snapshot eval again (Mac, the same corpus, a new page load of the live sites, run-after5): recall 90% / 93%
  after against 87% / 90% before, custom 32% (26%), icon-only named or hinted 98%, named when the page names it 100%,
  precision 90% (90%), tokens +1.8%; all three gates pass. Within noise of run-after4: the fixes change tapping and
  staleness, the snapshot only through the icon budget (more icons can be listed on pages with covered ones) and the
  time budget (not reached on the corpus).
- Relay's Bazel build of the fixed branch, installed over the widget-only build on 50C89706 (data kept); the binary
  carries `snap.degraded`, `NS.noteAction`, the give-back refusal and the plugin's word `tap_at_unsupported`. The claim
  now says `features: ["tasks", "tap_at"]`.
- Smoke modes on it (50C89706): default pass; extras 30/30 (the first run, under load from the eval, the Lab build and
  the campaign, failed 2: "the bar counts the refused command", whose screenshot shows the bar saying "it asked 1
  time" a moment after the state was read, and "the next command after Give back carries the note"; two reruns right
  after, 30/30 each); permissions 13/13; offscreen 57/57; tasks (basic) 48/48; popups check 33/33.
- The real model: D1, D2, D4 3/3 (above).

Before the second review (900d178fb3, same rebase):

- `tools/relay-lab-check.sh`: pass (imports, one directory per target, `swift build` of the three packages, the Lab).
- `RelayAgentSessionTests` on 58C08412: 67 of 67.
- Hermes plugin tests: 74 of 74.
- Smoke modes on 50C89706 (carol): default pass, eval pass, extras 30/30, permissions 13/13 (after clearing a second
  bot's stale Always Allow that Stop and Forget does not forget), durability 27/27, apps 16/16, native helpers 37/37,
  context 23/23, widgets 42/44 then 41/44 (the widgets workstream's racy checks, fixed there in 058d6a42a4: 72/72 with
  that smoke), tg-widgets 25/25, offscreen 57/57, tasks (basic) 48/48, off-default pass, off-extras 30/30,
  off-permissions 13/13, popups 33/33.
- The server plugin (`infra/relay-browser`) is unchanged; its Go tests were not rerun (it passes the new `tap_at`
  feature through: lowercase, under 32 characters).

## Unverified

- **Which drop path ASC's "+" hit.** A read-only `client_browser_eval` on the owner's phone, with ASC's People page
  open, would settle it:
  `const b=[...document.querySelectorAll('*')].filter(e=>/^\s*$/.test(e.innerText||'')&&e.getBoundingClientRect().width>20&&e.getBoundingClientRect().width<60&&getComputedStyle(e).backgroundColor==='rgb(0, 113, 227)'); return b.slice(0,3).map(e=>({html:e.outerHTML.slice(0,300),cursor:getComputedStyle(e).cursor,parent:e.parentElement.outerHTML.slice(0,200)}))`
  (the colour is a guess at ASC's blue; adjust from the screenshot). With the new driver it should either be listed
  (`hint="plus, next to …"`) or tappable with `tap_at`.
- Timing on a phone (simulator p95 86 ms, max 183 ms).
- `tap_at` on a file input, a `target=_blank` link or `window.open` on a staged page (the guards are page-level and
  apply to any synthetic tap, but no probe covers `tap_at` specifically).
- Pinch-zoomed device-width pages: the simulator did not zoom them (their minimum and maximum zoom are 1).

## Open

- Custom controls with no cursor, role or tabindex (custom recall 29%): `tap_at` reaches them; tapping by visible text
  (review #27) would reach the text-bearing ones without a screenshot.
- Cross-origin frames (consent walls, embedded forms) are neither listed nor reachable on iOS.
- Run the harness at the simulator's 402×874 so Mac and simulator lay pages out alike.
