# Relay QA checklist: the browser, the island and the Live Activity

Status: **release gate** (2026-12-14). Owner: "our development pipeline is very bad. I see many obvious bugs". The
browser v2/v3 releases passed 69/69 scripted checks and still shipped «+» replacing the page on screen: the scripts
drove the debug remote (state in, state out) and only ever walked the happy path. This checklist is what a person
does with the app; `tools/relay_qa_smoke.py` does the most important part of it with real taps.

## The rule

**No Relay release (TestFlight, App Store, the owner's phone) without:**

1. `tools/relay_qa_smoke.py` green on the release build, on a simulator (Mojo), with its report
   (`<out>/report.md` and the screenshots) attached to the release notes;
2. this checklist walked by hand for every area the release touches (the "Touches" column of the release's commits),
   plus the **Always** rows, each row marked ✅ / ❌ / n/a in a copy of the table below kept with the release
   (`~/relay-builds/qa/releases/<version>.md`);
3. every ❌ either fixed or written into the release notes as a known issue with the owner's OK;
4. the Telegram parity check (below) for any new or changed screen.

A release whose report is missing is not a release. Happy-path scripts (`relay-browser-v2-shots.py`,
`relay-agent-browser-smoke.py`) stay useful as regressions, but they do not count as QA.

## How to run it

- **Simulator:** Mojo, "Relay Agent Browser iPhone" `50C89706-9F27-4A37-9142-71231DAF2529` (carol on mmdev). Never boot
  a simulator on the mini. `DEVELOPER_DIR=$HOME/Applications/Xcode.app/Contents/Developer` on Mojo.
- **Build:** one heavy build at a time (lock `~/relay-builds/qa-build.lock`); the debug_sim_arm64 `.ipa`'s `.app` copied
  over the installed bundle (CLAUDE.md "whole-.app copy"; data kept).
- **Servers:** mmdev on the mini's 8065 and the fixtures (8895 `tools/relay-browser-v2-fixtures`, 8893
  `tools/relay-agent-browser-testpage`, 8896) forwarded to Mojo (`rex -S Mojo forward ls`, session `mojo-build-jobs`).
- **Agent side:** the dev bot `relaybrowser` (mmdev bot `agent-browser`). Its token stays on the mini
  (`~/.hermes/profiles/relaybrowser/.env`): the API side runs on the mini, the device side (AXe, simctl, the debug
  remote) on Mojo. `~/relay-builds/qa/shim/` (xcrun, axe) and `~/relay-builds/qa/harness/tools/` (relay-remote.py,
  relay-axe.py proxies through `~/relay-builds/qa/bin/mojoexec.py`) let the existing scripts run that way unchanged.
- **Smoke:** `tools/relay_qa_smoke.py --udid 50C89706-9F27-4A37-9142-71231DAF2529 --rex-host Mojo --sync --agent --out <dir>`
  from the mini with the dev bot's env loaded (`set -a; . ~/.hermes/profiles/relaybrowser/.env; set +a`); on Mojo itself
  drop `--rex-host` and pass `--axe`. Web pages are not in the accessibility tree, nor are Telegram's alerts and minimized
  strip: the script reads those by OCR (`relay-axe.py ocr`). A debug build adds navigation counts from the debug remote
  (a release build skips those rows).

- **Known quirks:** the dev bot may run an older Hermes plugin than the release (0.25.4 on 2026-12-14: no `lang` on
  commands, so a new English conversation shows Russian agent chrome until the bot writes); note the plugin version
  in the report. `tools/relay-browser-kit-test.sh` pins Command Line Tools on Mojo and still fails now and then with
  "plugin for module 'TestingMacros' not found" while other jobs run: run it again.

## Testability and language (every Relay control)

- Every control has an `accessibilityIdentifier` (`relay-browser-*`, `relay-tab-*`, `relay-start-*`, `relay-island*`),
  the button trait, and a label in **Telegram's** language: Relay's words follow Telegram's in-app language
  (`AgentBrowserSession.telegramLanguage`, `RelayProgressProps.uiLanguage`), never iOS's or the conversation's, so a
  screen never mixes them. Check both RU and EN.
- VoiceOver reads only the screen on top (the browser over the chats, the overview over the browser).
- Long presses open Telegram's ContextController (`RelayMenuTrigger`), never a `UIMenu`.
- List-like content follows Telegram's text size (`RelayTextSize`, `listsFontSize`); panels and tiles keep theirs.
- Runner scenarios live in `tools/relay_qa/scenarios/browser/` (`docs/relay-pipeline.md`); every fixed bug gets one,
  red on the bad build and green on the fix, listed in `tools/relay_qa/regressions.json`.

## Telegram parity (every new or changed screen)

The app must feel like Telegram. Compare the screen with the fork's own Telegram screen that does the same job
(sheets ↔ Telegram's action sheets and `textAlertController`, lists ↔ ItemList, the browser ↔ Telegram's in-app
browser, the minimized strip ↔ Telegram's minimized web apps): components, motion (springs, durations), haptics,
typography (SF, Telegram's sizes), theme colours (light, dark, the person's accent), and behaviour (swipe to dismiss,
tap outside, back gesture). Any difference is a bug unless it is written down as a decision.

## The checklist

Legend: **A** = always (every release); otherwise run when the release touches that area. "Smoke" = covered by
`relay_qa_smoke.py` with real taps (still look at its screenshots).

### Tabs (the tab overview ⧉)

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| T1 | Apps → Browser → a site → ⧉ → «+» | a new tab with the start page; ⧉ again lists **both** (the site and «Новая вкладка») | A | ✓ |
| T2 | ⧉ → tap the other card | it comes forward; the one you left stays in «Ваши» (minimized, in Telegram's strip) | A | ✓ |
| T3 | ⧉ → tap the current card (blue outline) | the overview closes, nothing else changes | A | ✓ |
| T4 | ✕ on a minimized card, on the current card, on the last card | each closes; the last one leaves «Вкладок нет» and the strip is gone | A | ✓ |
| T5 | ⧉ with 0, 1 and 8+ tabs | empty footer «Вкладок нет»; one card; the grid scrolls, the bar stays | | |
| T6 | ⧉ while an agent page is watched → «+» / a card of yours | the agent page goes back offscreen (its card stays, the task goes on); the island shows it | A | ✓ (`--agent`) |
| T7 | ✕ on an agent card | asks «Остановить «…»?»; Отмена keeps it; Стоп stops it and its card goes | A | ✓ (`--agent`) |
| T8 | «Стоп» on the agents' group | asks first; stops every agent task | | |
| T9 | a background card: tap / ▶⏸ / ✕ / long-press | its page opens as **your** tab; play/pause toggles audio; ✕ stops it; the menu has Показать / Пауза / Остановить | | |
| T10 | the minimized strip at the bottom of the chats (Telegram's) | a start page reads «Новая вкладка», not about:blank; its ✕ closes; a tap maximizes | A | ✓ |
| T11 | cards' pictures | the site's top; a start page's own picture (not a white square); agent pages refresh every few seconds | | |
| T12 | footer | «Виталик · 2 · фон · 1»; only yours: «2 вкладки»; nothing: «Вкладок нет» | | |

### Address bar and navigation

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| N1 | tap the bar, type a host (`example.com`), Go | the page opens; the bar shows the host with 🔒 | A | ✓ |
| N2 | type words, Go | a DuckDuckGo search | | |
| N3 | type a local address without a scheme (`127.0.0.1:8895/dns.html`), Go | opens over http (Safari's rule for local hosts) | | ✓ |
| N4 | a typed host that fails (bad name, https on an http-only host) | Telegram's error page, the bar shows what you typed | | |
| N5 | ‹ after two pages; long-press ‹ | back one page; the back list | A | ✓ |
| N6 | ‹ on a tab's first site | back to the tab's start page (Safari); ‹ on a start page does nothing; never closes the tab | A | ✓ |
| N7 | ⋯ → Свернуть в чат, Закрыть, A− A+, Найти на странице, Быстрый просмотр, Обновить, Поделиться, Открыть в Safari, В избранное, Сохранить в Файлы, Очистить историю | each works; the whole menu in one language | A | ✓ (language) |
| N8 | scroll a long page down / up / tap the capsule | the bar collapses to the host capsule; restores | A | |
| N9 | focus the bar on a page / on the start page; ✕ | the list (recent, bookmarks) / the hub's suggestions; ✕ restores the page, no keyboard left over | A | |
| N10 | the keyboard: focus a page's field; rotate; dismiss | the bar and dock ride above it; nothing covered; no jump on dismiss | | |
| N11 | swipe the sheet down (the status-bar area) | minimizes into Telegram's strip, like Telegram's browser | A | |

### Start page («Relay-хаб»)

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| S1 | Apps → Browser | the hub, no keyboard; sections in order: Сейчас идёт · Избранное · Из ваших чатов · Попросить … · Приложения | A | ✓ |
| S2 | a favourite tile; ⋯ → В избранное on a page; long-press a tile → Убрать | opens in this tab; added; removed | A | |
| S3 | «Изменить» → drag, ⊖, Готово | order and removals saved; a refresh while editing waits | | |
| S4 | «Из ваших чатов» row; «Все» | opens the link here; the sheet with every link | | |
| S5 | an ask chip | the bot's DM with the request typed after any draft (never replacing it), not sent | | |
| S6 | «Сейчас идёт» card: needs-you «Открыть», working «Смотреть», background «Открыть», «Все · N» | the page / the overview | | |
| S7 | an account with nothing (no favourites, tasks, links) | the empty line and the field only | | |
| S8 | typing in the bar over the hub | Сайты, Попросить …, Из ваших чатов, Поиск; Return opens the top result | | ✓ |

### Agent (dev bot `relaybrowser`)

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| G1 | ask the bot for a task on the DNS stand-in | the dock under the page, the step in Russian, the cursor and ring, glow | A | ✓ (page opens, `--agent`) |
| G2 | needs you (MFA hand-over); tap the small code field (the page zooms) | orange dock «Ваш ход», spotlight stays on the field after the zoom, Готово / Не могу; the island and the edge glow orange | A | |
| G3 | confirm (checkout) | «… спрашивает · site», rows, Отклонить / Разрешить один раз; each answer reaches the bot | A | |
| G4 | a tap on the page while it drives | «Страница у вас», Продолжить resumes | | |
| G5 | Стоп (long-press the dock), ✕ on the agent page | ✕ asks Свернуть / Остановить задачу; each does that | A | |
| G6 | done panel | «✓ N шагов · M мин», the answer, Закрыть / В чат | | |
| G7 | the agent's page minimized while it drives | the task goes on offscreen; the island shows the step | | |
| G8 | two tasks at once; the cap | both cards; the 4th page refused with a reason | | |
| G9 | cloud task | «☁ в облаке» label, На телефон | | |

### Island and Live Activity

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| I1 | a task working, Relay in the chat | the compact island with the step; a tap opens the page; long-press the menu | A | ✓ (tap, `--agent`) |
| I2 | needs you | expanded orange island, clear of the back button; swipe up collapses | A | |
| I3 | background tabs only | «🌐 ▶N»; its menu | | |
| L1 | Relay to the background while a task works | the Live Activity: Dynamic Island compact / expanded, the lock screen | A | |
| L2 | a hand-over while backgrounded | needs-you with the alert | | |
| L3 | Relay killed, the server pushes (phase B) | the step, needs you, done arrive by APNs | | |
| L4 | relaunch | the activity continues or ends cleanly; no duplicate | | |

### Layout and appearance

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| V1 | dark and light (the system's and Relay's theme) | every Relay view follows; no white flashes | A | |
| V2 | Dynamic Type (largest, smallest) | no clipped labels in the bar, dock, overview, hub | | |
| V3 | landscape | the bar, dock, overview grid and island lay out | | |
| V4 | iPad (regular width) and iPhone Duo | Telegram's chrome on iPad with ⧉ in its header (the overview and «+»); the band on Duo | | |

### Interplay and old features

| # | Flow | Expected | A | Smoke |
| --- | --- | --- | --- | --- |
| O1 | a link in a chat while a tab is open | opens as a new tab; the other stays in «Ваши» | A | |
| O2 | the Apps drawer and the Apps tab's Browser while tabs exist | a new start-page tab; the others stay | | |
| O3 | Instant View, a PDF, a document | Telegram's chrome (no bottom bar), back works | | |
| O4 | Поделиться, Открыть в Safari, a download (Save to Files), Найти на странице | work as in Telegram | | |
| O5 | background tabs with audio + the person's browsing | audio keeps playing; the island ▶; the overview's ▶⏸ | | |

## Releases

Copy the tables into `~/relay-builds/qa/releases/<version>.md`, mark each row, attach the smoke report, and link the
file in the release notes.
