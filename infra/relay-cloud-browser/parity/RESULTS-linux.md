# Standard tier parity gate: Mac tier (Swift executor, macOS WKWebView) vs Linux Playwright WebKit (WPE), executor_py

Run 2026-12-06 08:51, 156 s, `parity/gate.py --linux`

**VERDICT: PASS** — median snapshot agreement 1.00 over 35 pages (gate ≥ 0.85); action outcomes agree on 241/242 steps = 99.6% (gate ≥ 95%).

## Engines

- **Mac tier (Swift executor, macOS WKWebView)**: maxTouchPoints 0, Touch/TouchEvent constructors no → the page script's tap path is **the mouse**; UA `Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)`
- **Linux Playwright WebKit (WPE), executor_py**: maxTouchPoints 0, Touch/TouchEvent constructors yes → the page script's tap path is **the mouse**; UA `Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Safari/605.1.15`

## Snapshot agreement (kind + name, first 60, multiset Jaccard)

| page | group | Mac tier (Swift executor, macOS WKWebView) listed | Linux Playwright WebKit (WPE), executor_py listed | agreement |
|---|---|---|---|---|
| mdn-click | public | 20 | 19 | 70% |
| apple-design-resources | public | 11 | 11 | 83% |
| mui-slider | public | 21 | 22 | 87% |
| wikipedia-article | public | 43 | 38 | 88% |
| mui-button | public | 17 | 17 | 89% |
| choices-js | public | 16 | 15 | 94% |
| aria-apg-combobox | public | 18 | 17 | 94% |
| aria-apg-menubutton | public | 19 | 18 | 95% |
| github-swift | public | 47 | 47 | 96% |
| github-repo | public | 53 | 53 | 96% |
| craigslist-sf | public | 34 | 35 | 97% |
| fx-asc-people | fixtures | 15 | 15 | 100% |
| fx-pointer-everywhere | fixtures | 60 | 60 | 100% |
| fx-calib | fixtures | 0 | 0 | 100% |
| fx-calib-wide | fixtures | 0 | 0 | 100% |
| shop-page | fixtures | 12 | 12 | 100% |
| shop-article | fixtures | 0 | 0 | 100% |
| shop-offscreen-probe | fixtures | 11 | 11 | 100% |
| wikipedia-portal | public | 19 | 19 | 100% |
| hackernews | public | 60 | 60 | 100% |
| python-docs | public | 19 | 19 | 100% |
| arxiv-list | public | 54 | 54 | 100% |
| todomvc-react | public | 2 | 2 | 100% |
| apple-dev-home | public | 13 | 13 | 100% |
| apple-dev-docs-wkwebview | public | 14 | 14 | 100% |
| apple-asc-help | public | 15 | 15 | 100% |
| apple-iphone | public | 15 | 15 | 100% |
| shadcn-combobox | public | 21 | 21 | 100% |
| radix-dropdown | public | 10 | 10 | 100% |
| shoelace-button | public | 9 | 9 | 100% |
| flatpickr | public | 8 | 8 | 100% |
| openstreetmap | public | 14 | 14 | 100% |
| bbc-news | public | 6 | 6 | 100% |
| imdb-title | public | 0 | 0 | 100% |
| realworld-conduit | public | 18 | 18 | 100% |

35 pages: median 100%, 27 at 95% or more, 33 at 85% or more.

Skipped (a bot wall on either side): npm-package, stackoverflow-questions.

## Action outcomes

241 of 242 steps agree (ok, error, URL after, page state probe).

| plan | step | action | difference | outcomes |
|---|---|---|---|---|
| form | 8 | click | ok True vs None; error None vs target_not_found; url http://127.0.0.1:54799/form.html vs None; state "Picked: Address 10" vs null | clicked “Address 10” button. /  |

## Known differences (reported, not gating)

| plan | step | what | values |
|---|---|---|---|
| shop-eval | 3 | no isolated world on the Python side: page globals are visible | null vs "Relay Agent Test Shop" |

## Notes

- Both sides run the phone's page scripts (js/agent, checked against the Swift sources by sync_js.py before the run); the Python side runs them in the page's main world under a random namespace (no isolated world).
- eval on the Python side always runs in the page's world: its results say `world: "page"`, `world_requested` and a `note` when the bot asked for the isolated one (the known difference above).
- Tap path: the page script copies a finger only where navigator.maxTouchPoints > 0 and Touch/TouchEvent exist. Every engine measured here reports maxTouchPoints 0 (Playwright's has_touch does not raise it), so all take the mouse path, as the Mac tier does; the phone itself takes the finger path.
- A Playwright page starts with an about:blank history entry that a WKWebView lacks: `back` onto it is answered "cannot go back: no history" and the page goes forward again (a reload of that page).
- Snapshot lists differ where layout differs: fonts (Linux has no Apple system fonts, so less fits in the viewport), and live pages that changed between the two loads. Steps whose target is not on one side's screen count as differences.
- Public pages behind a bot wall on either side are skipped; local pages are run one at a time, public ones three at a time, each step on both sides at once.
