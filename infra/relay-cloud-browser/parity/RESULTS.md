# Standard tier parity gate: Mac tier (Swift executor, macOS WKWebView) vs Playwright WebKit on macOS, executor_py

Run 2026-12-06 08:45, 138 s, `parity/gate.py `

**VERDICT: PASS** — median snapshot agreement 1.00 over 36 pages (gate ≥ 0.85); action outcomes agree on 246/246 steps = 100.0% (gate ≥ 95%).

## Engines

- **Mac tier (Swift executor, macOS WKWebView)**: maxTouchPoints 0, Touch/TouchEvent constructors no → the page script's tap path is **the mouse**; UA `Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)`
- **Playwright WebKit on macOS, executor_py**: maxTouchPoints 0, Touch/TouchEvent constructors yes → the page script's tap path is **the mouse**; UA `Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Safari/605.1.15`

## Snapshot agreement (kind + name, first 60, multiset Jaccard)

| page | group | Mac tier (Swift executor, macOS WKWebView) listed | Playwright WebKit on macOS, executor_py listed | agreement |
|---|---|---|---|---|
| mdn-click | public | 20 | 21 | 78% |
| apple-design-resources | public | 11 | 11 | 83% |
| mui-button | public | 17 | 17 | 89% |
| mui-slider | public | 21 | 22 | 95% |
| fx-asc-people | fixtures | 15 | 15 | 100% |
| fx-pointer-everywhere | fixtures | 60 | 60 | 100% |
| fx-calib | fixtures | 0 | 0 | 100% |
| fx-calib-wide | fixtures | 0 | 0 | 100% |
| shop-page | fixtures | 12 | 12 | 100% |
| shop-article | fixtures | 0 | 0 | 100% |
| shop-offscreen-probe | fixtures | 11 | 11 | 100% |
| wikipedia-article | public | 43 | 43 | 100% |
| wikipedia-portal | public | 19 | 19 | 100% |
| hackernews | public | 60 | 60 | 100% |
| github-repo | public | 53 | 53 | 100% |
| github-swift | public | 47 | 47 | 100% |
| npm-package | public | 19 | 19 | 100% |
| python-docs | public | 19 | 19 | 100% |
| arxiv-list | public | 54 | 54 | 100% |
| craigslist-sf | public | 34 | 34 | 100% |
| todomvc-react | public | 2 | 2 | 100% |
| apple-dev-home | public | 13 | 13 | 100% |
| apple-dev-docs-wkwebview | public | 14 | 14 | 100% |
| apple-asc-help | public | 11 | 11 | 100% |
| apple-iphone | public | 15 | 15 | 100% |
| shadcn-combobox | public | 21 | 21 | 100% |
| radix-dropdown | public | 10 | 10 | 100% |
| shoelace-button | public | 9 | 9 | 100% |
| aria-apg-menubutton | public | 19 | 19 | 100% |
| aria-apg-combobox | public | 18 | 18 | 100% |
| flatpickr | public | 8 | 8 | 100% |
| choices-js | public | 16 | 16 | 100% |
| openstreetmap | public | 14 | 14 | 100% |
| bbc-news | public | 6 | 6 | 100% |
| imdb-title | public | 0 | 0 | 100% |
| realworld-conduit | public | 18 | 18 | 100% |

36 pages: median 100%, 33 at 95% or more, 34 at 85% or more.

Skipped (a bot wall on either side): stackoverflow-questions.

## Action outcomes

246 of 246 steps agree (ok, error, URL after, page state probe).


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
