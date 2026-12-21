# Browser tabs and start page: open, switch, add and close tabs like Safari and Telegram (spec, 2026-12-14)

Tier: **T1** (an existing feature, browser v3 Phase 3.1/3.3, re-specified with acceptance flows after the owner found
«+» replacing the current tab). Area: `browser`. Branch: `relay/qa-fixes` (fixes), `relay/pipeline` (scenarios).
This is the pipeline's dry-run spec (docs/relay-pipeline.md): it shows what docs/relay-browser-v2.md §3.1 should have
said. The design itself is unchanged; see that document.

## The ask

Owner, 2026-12-14: «the + button, instead of opening a new browser tab, replaces the current one». A person expects
Safari's tab model: «+» adds a tab and keeps the others; ✕ closes that one tab; «Готово» changes nothing.

## Design source

- Overview: `~/prototypes/relay-browser-lab/screens/png/rec-tabs.png`, `st-tabs-grid.png`.
- Start page: `start-relay-light.png`, `start-relay-dark.png`, `start-relay-typing.png`.

## Telegram reference

| Surface | Telegram screen it mirrors | Component used today | Must match |
|---|---|---|---|
| Tab overview | Telegram's minimized browsers (`MinimizedContainer`) and its own browser tabs | custom `UIView` grid on a `ViewController` | appear/dismiss spring, card radius and shadow, ✕ hit area ≥ 44 pt, theme colours |
| Card long-press | Chat list long-press | `UIMenu` ✗ | `ContextController` with preview |
| «Стоп» for a task | «Delete chat?» | `textAlertController` ✓ | destructive red, Cancel bold |
| Start page lists | Settings / chat list rows | custom rows | ItemList row heights and insets, separators |
| Bottom bar | Telegram browser's bar | `GlassBarButtonComponent` ✓ | labels are buttons for VoiceOver |

## Acceptance flows

Standard invariants apply (create adds exactly one; close removes exactly that one; cancel/back changes nothing).

**TABS-F1.** Person opens Apps → Browser → sees the start page (sections, «Поиск или адрес» in the bar) → still true:
the keyboard is not raised by itself.

**START-F1.** Person taps the bar, types an address (`http://…`), Go → sees the page → still true: the bar shows its
host.

**START-F2.** Person types a local address without a scheme (`127.0.0.1:8895/long.html`), Go → sees the page →
still true: history records the page's title, not «about:blank».

**TABS-F2.** Person has a page open → taps ⧉ → taps «+» → sees a new start page → still true: ⧉ lists one more tab
than before; the earlier page is listed and opens where it was.

**TABS-F3.** Person has two tabs → ⧉ → ✕ on one card → the overview lists one tab → still true: the one left is the
one not closed.

**TABS-F4.** Person has a page open → ⧉ → «Готово» → sees the same page → still true: ⧉ lists the same tabs.

**TABS-F9 (rc-4, the owner: «слева снизу где сейчас в таббаре кнопка с виталиком вставим кнопку для открытия
браузера»).** The round slot left of the floating tab bar is the person's browser, always (Telegram's browser glyph,
the Apps circle's size, glass and place, mirrored; identifier `relay-browser-entry-tabbar`). Tap with no tab of the
person's → a new start page; with one → that tab comes forward (Telegram's maximize); with several → the tab overview
(the agent's hidden pages are never «the person's tab»). Long press → Telegram's context menu «Новая вкладка» (a new
start page), «Все вкладки» (the overview) and, while the otter is hidden, «Показать выдру» (the otter is back) →
still true: the tabs are the same ones (create adds exactly one, only through «Новая вкладка»); cancel changes nothing.
iOS and Android, iPhone and iPad. (`browser/tabbar-button-opens`, `browser/tabbar-button-menu`,
`android/browser-tabbar-button`)

Edge cases run as exploration (docs/relay-qa-checklist.md rows T1–T10, N1–N7): many tabs, ✕ on the current card,
a minimized start page's title, RU/EN, dark, AX-XL, the small iPhone; a scheme-less `IP:port/path` (bug B7).

## Things this could break

Telegram's minimized browsers strip, chat links opening in the browser, the island over the overview, background tabs
in «Фоновые», agent task cards («Задачи агента»), the start page's «Сейчас идёт».

## Testability

Identifiers: `relay-browser-entry-tabbar` (rc-4, TABS-F9; its menu's rows are Telegram's ContextController items, tapped by
their text), `relay-tab-overview`, `relay-tab-overview-new`, `relay-tab-overview-done`, `relay-tab-card-<group>`,
`relay-tab-card-close-<group>`, `relay-tab-overview-stop-<group>`, `relay-browser-start-page`, `relay-start-*`. The
bottom bar's buttons (Back, Address, Tabs, Menu) have labels but no identifiers and no button trait (bug).

### Not tapped, because

- `relay-tab-card-agent`, `relay-tab-card-close-agent`, `relay-tab-overview-stop-agent` — agent cards need a live
  task from the dev bot; covered by `tools/relay_qa_smoke.py --agent` (rows G*) in the real-model pass.
- `relay-tab-card-background`, `relay-tab-card-close-background`, `relay-tab-overview-stop-background` — background
  tabs need an app's `relay.background.open`; covered by the background-tabs suite.
- `relay-start-app-*` — open mini apps: the apps area's scenarios (`apps/…`) own them.
- `relay-start-chat-*`, `relay-start-chats-all` — open a chat or the full «From your chats» list: the chat area.
- `relay-typing-site-*` — the typing list's rows are one control repeated, one row per site, in recency order:
  `browser/address-suggestions-one-per-page` taps a listed page's row and then another site's row (each opens its
  site), choosing them by what the row says, so which indices it taps depends on the lane's history.
- `relay-browser-share`, `relay-browser-open-in` — iPad's top bar: they hand the page to the system (the share sheet,
  Safari), outside Relay; Telegram's own buttons, unchanged by Relay.
- `relay-start-ask-*` — «ask the agent about this site» chips: they appear only for a site the agent itself visited
  (`StartAsk`, a real-model task first) and write a request into the bot's composer. Not exercised by a scenario in
  rc-1 (seen on rc-fix after the agent smoke's DNS task); a scenario needs a seed for the agent's visit history (rc-2).
- `relay-start-recent-*` — a tap opens the site, the same load as a typed address (`browser/typed-local-address`);
  the long press is `browser/card-menu-is-telegram`.
- `relay-hub-card-*` — the Hub's cards (seen under the browser while it slides in): the hub area's scenarios.
